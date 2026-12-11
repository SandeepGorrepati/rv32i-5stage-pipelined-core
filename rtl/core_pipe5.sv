`timescale 1ns/1ps
// RV32I 5-stage pipeline
// IF -> ID -> EX -> MEM -> WB
// Includes forwarding + load-use hazard stall
// Control hazard fix: flushes both IF/ID and ID/EX on a taken branch, JAL, or JALR

module core_pipe5 #(
  parameter XLEN = 32,
  parameter IMEM_WORDS = 64,
  parameter IMEM_HEX = "build/padded.hex",
  parameter DMEM_WORDS = 64
)(
  input  wire             clk,
  input  wire             rst,
  output reg  [XLEN-1:0]  pc,
  output reg              illegal_insn,
  output wire [XLEN-1:0]  dbg_x10
);

  reg [31:0] imem [0:IMEM_WORDS-1];
  reg [31:0] dmem [0:DMEM_WORDS-1];
  integer i;

  localparam NOP = 32'h00000013;

  initial begin
    for (i = 0; i < IMEM_WORDS; i = i + 1)
      imem[i] = NOP;
    for (i = 0; i < DMEM_WORDS; i = i + 1)
      dmem[i] = 0;
    $readmemh(IMEM_HEX, imem);
  end

  wire [31:0] instr_f = imem[pc[($clog2(IMEM_WORDS)+1):2]];

  // ---------------- IF/ID ----------------
  reg ifid_valid, idex_valid, exmem_valid, memwb_valid;
  reg [31:0] exmem_pc, memwb_pc;
  reg [31:0] ifid_pc;
  reg [31:0] ifid_instr;

  // ---------------- Decode ----------------
  wire [6:0] op_d  = ifid_instr[6:0];
  wire [4:0] rd_d  = ifid_instr[11:7];
  wire [2:0] f3_d  = ifid_instr[14:12];
  wire [4:0] rs1_d = ifid_instr[19:15];
  wire [4:0] rs2_d = ifid_instr[24:20];
  wire [6:0] f7_d  = ifid_instr[31:25];

  wire [31:0] imm_i_d = {{20{ifid_instr[31]}}, ifid_instr[31:20]};
  wire [31:0] imm_s_d = {{20{ifid_instr[31]}}, ifid_instr[31:25], ifid_instr[11:7]};
  wire [31:0] imm_b_d = {{19{ifid_instr[31]}}, ifid_instr[31], ifid_instr[7],
                         ifid_instr[30:25], ifid_instr[11:8], 1'b0};
  wire [31:0] imm_j_d = {{11{ifid_instr[31]}}, ifid_instr[31], ifid_instr[19:12],
                         ifid_instr[20], ifid_instr[30:21], 1'b0};

  wire [31:0] imm_u_d = {ifid_instr[31:12], 12'b0};

  // Explicit subset legality prevents unsupported encodings from silently
  // executing as a different instruction (e.g. LB as LW, MUL as ADD).
  wire decode_legal =
    ((op_d == 7'h33) && ((f7_d == 0) ||
      ((f7_d == 7'h20) && ((f3_d == 0) || (f3_d == 5))))) ||
    ((op_d == 7'h13) && ((f3_d == 1) ? (f7_d == 0) :
      ((f3_d == 5) ? ((f7_d == 0) || (f7_d == 7'h20)) : 1'b1))) ||
    ((op_d == 7'h03) && (f3_d == 2)) ||
    ((op_d == 7'h23) && (f3_d == 2)) ||
    ((op_d == 7'h63) && (f3_d != 2) && (f3_d != 3)) ||
    (op_d == 7'h6f) || ((op_d == 7'h67) && (f3_d == 0)) ||
    (op_d == 7'h37) || (op_d == 7'h17);

  wire [31:0] rf_rd1, rf_rd2;

  // ---------------- MEM/WB ----------------
  reg [31:0] memwb_wdata;
  reg [4:0]  memwb_rd;
  reg        memwb_we;

  // ---------------- WB -> regfile ----------------
  // MEM/WB drives the falling-edge register file directly.
  // An extra WB register delays writes and breaks distance-three dependencies.

  regfile u_rf(
    .clk(clk),
    .rst(rst),
    .we(memwb_we),
    .rs1(rs1_d),
    .rs2(rs2_d),
    .rd(memwb_rd),
    .wd(memwb_wdata),
    .rd1(rf_rd1),
    .rd2(rf_rd2),
    .dbg_addr(5'd10),
    .dbg_data(dbg_x10)
  );

  // ---------------- ID/EX ----------------
  reg [31:0] idex_pc;
  reg [31:0] idex_rs1_val;
  reg [31:0] idex_rs2_val;
  reg [31:0] idex_imm;
  reg [4:0]  idex_rd;
  reg [4:0]  idex_rs1;
  reg [4:0]  idex_rs2;
  /* verilator lint_off UNUSED */
  reg [2:0]  idex_f3;  // reserved pipeline funct3 placeholder
  /* verilator lint_on UNUSED */
  reg        idex_regwrite;
  reg        idex_is_load;
  reg        idex_is_store;
  reg        idex_is_branch;
  reg        idex_is_jal;
  reg        idex_is_jalr;
  reg        idex_alu_pc;
  reg        idex_alu_imm;
  reg [3:0]  idex_alu_op;

  localparam [3:0]
    ALU_ADD  = 4'h0,
    ALU_SUB  = 4'h1,
    ALU_AND  = 4'h2,
    ALU_OR   = 4'h3,
    ALU_XOR  = 4'h4,
    ALU_SLL  = 4'h5,
    ALU_SRL  = 4'h6,
    ALU_SRA  = 4'h7,
    ALU_SLT  = 4'h8,
    ALU_SLTU = 4'h9;

  // ---------------- EX/MEM ----------------
  reg [31:0] exmem_alu;
  reg [31:0] exmem_store_data;
  reg [31:0] exmem_wb_data;
  reg [4:0]  exmem_rd;
  reg        exmem_regwrite;
  reg        exmem_is_load;
  reg        exmem_is_store;

  wire [31:0] dmem_rdata = dmem[exmem_alu[($clog2(DMEM_WORDS)+1):2]];

  // ---------------- Hazard detect ----------------
  /* verilator lint_off UNUSED */
  wire id_uses_rs2;  // exported by hazard unit for debug/extension
  /* verilator lint_on UNUSED */
  wire load_use_hazard;

  hazard_detection_unit u_hazard_detection (
    .op_d(ifid_valid && decode_legal ? op_d : 7'b0),
    .idex_is_load(idex_is_load),
    .idex_rd(idex_rd),
    .rs1_d(rs1_d),
    .rs2_d(rs2_d),
    .id_uses_rs2(id_uses_rs2),
    .load_use_hazard(load_use_hazard)
  );

  // ---------------- Forwarding ----------------
  wire [31:0] ex_rs1_fwd;
  wire [31:0] ex_rs2_fwd;

  forwarding_unit u_forwarding (
    .idex_rs1_val(idex_rs1_val),
    .idex_rs2_val(idex_rs2_val),
    .idex_rs1(idex_rs1),
    .idex_rs2(idex_rs2),
    .exmem_regwrite(exmem_regwrite),
    .exmem_is_load(exmem_is_load),
    .exmem_rd(exmem_rd),
    .exmem_alu(exmem_alu),
    .memwb_we(memwb_we),
    .memwb_rd(memwb_rd),
    .memwb_wdata(memwb_wdata),
    .ex_rs1_fwd(ex_rs1_fwd),
    .ex_rs2_fwd(ex_rs2_fwd)
  );

  // ---------------- Execute / ALU ----------------
  wire [31:0] ex_a   = idex_alu_pc ? idex_pc : ex_rs1_fwd;
  wire [31:0] ex_b   = idex_alu_imm ? idex_imm : ex_rs2_fwd;
  wire [31:0] ex_alu;
  wire        ex_zero_unused;

  alu #(.XLEN(XLEN)) u_alu (
    .a(ex_a),
    .b(ex_b),
    .op(idex_alu_op),
    .y(ex_alu),
    .zero(ex_zero_unused)
  );

  // Branch condition now decodes funct3 (was: BEQ-only, which mishandled BNE/BLT/...)
  wire ex_eq  = (ex_rs1_fwd == ex_rs2_fwd);
  wire ex_lt  = ($signed(ex_rs1_fwd) < $signed(ex_rs2_fwd));
  wire ex_ltu = (ex_rs1_fwd < ex_rs2_fwd);
  reg  ex_branch_cond;
  always @(*) begin
    case (idex_f3)
      3'b000: ex_branch_cond = ex_eq;    // BEQ
      3'b001: ex_branch_cond = ~ex_eq;   // BNE
      3'b100: ex_branch_cond = ex_lt;    // BLT
      3'b101: ex_branch_cond = ~ex_lt;   // BGE
      3'b110: ex_branch_cond = ex_ltu;   // BLTU
      3'b111: ex_branch_cond = ~ex_ltu;  // BGEU
      default: ex_branch_cond = 1'b0;
    endcase
  end
  wire ex_take_branch = idex_is_branch && ex_branch_cond;

  wire [31:0] ex_branch_tgt = idex_pc + idex_imm;
  wire [31:0] ex_jal_tgt    = idex_pc + idex_imm;
  wire [31:0] ex_jalr_tgt   = ex_alu & 32'hffff_fffe;
  wire [31:0] ex_pc_plus4   = idex_pc + 4;

  // ---------------- Control redirect ----------------
  reg        flush_ifid;
  reg [31:0] pc_next;

  // ---------------- Performance counters ----------------
  integer cycle_count;
  integer instr_count;
  integer stall_count;

  always @(*) begin
    flush_ifid = 0;
    pc_next    = pc + 4;

    if (ex_take_branch) begin
      pc_next    = ex_branch_tgt;
      flush_ifid = 1;
    end

    if (idex_is_jal || idex_is_jalr) begin
      pc_next    = idex_is_jalr ? ex_jalr_tgt : ex_jal_tgt;
      flush_ifid = 1;
    end
  end

  // ---------------- Sequential pipeline update ----------------
  always @(posedge clk) begin
    if (rst) begin
      ifid_valid <= 0; idex_valid <= 0;
      exmem_valid <= 0; memwb_valid <= 0;
      exmem_pc <= 0; memwb_pc <= 0;
      pc <= 0;
      ifid_instr <= NOP;
      ifid_pc <= 0;
      illegal_insn <= 0;


      memwb_wdata <= 0;
      memwb_rd <= 0;
      memwb_we <= 0;

      exmem_alu <= 0;
      exmem_store_data <= 0;
      exmem_wb_data <= 0;
      exmem_rd <= 0;
      exmem_regwrite <= 0;
      exmem_is_load <= 0;
      exmem_is_store <= 0;

      idex_pc <= 0;
      idex_rs1_val <= 0;
      idex_rs2_val <= 0;
      idex_imm <= 0;
      idex_rd <= 0;
      idex_rs1 <= 0;
      idex_rs2 <= 0;
      idex_f3 <= 0;
      idex_regwrite <= 0;
      idex_is_load <= 0;
      idex_is_store <= 0;
      idex_is_branch <= 0;
      idex_is_jal <= 0;
      idex_is_jalr <= 0;
      idex_alu_pc <= 0;
      idex_alu_imm <= 0;
      idex_alu_op <= ALU_ADD;

      cycle_count <= 0;
      instr_count <= 0;
      stall_count <= 0;
    end
    else begin
      illegal_insn <= 0;

      // Performance counters
      cycle_count <= cycle_count + 1;
      if (memwb_valid)
        instr_count <= instr_count + 1;
      if (load_use_hazard)
        stall_count <= stall_count + 1;


      // Valid bits distinguish real instructions (including NOP/x0 writes)
      // from bubbles inserted by reset, stalls and control redirects.
      memwb_valid <= exmem_valid;
      memwb_pc <= exmem_pc;
      exmem_valid <= idex_valid;
      exmem_pc <= idex_pc;

      // MEM stage
      if (exmem_is_store)
        dmem[exmem_alu[($clog2(DMEM_WORDS)+1):2]] <= exmem_store_data;

      memwb_wdata <= exmem_is_load ? dmem_rdata : exmem_wb_data;
      memwb_rd    <= exmem_rd;
      memwb_we    <= exmem_regwrite;

      // EX stage -> EX/MEM
      exmem_alu        <= ex_alu;
      exmem_store_data <= ex_rs2_fwd;
      exmem_rd         <= idex_rd;
      exmem_regwrite   <= idex_regwrite;
      exmem_is_load    <= idex_is_load;
      exmem_is_store   <= idex_is_store;
      exmem_wb_data    <= (idex_is_jal || idex_is_jalr) ? ex_pc_plus4 : ex_alu;

      // ID stage -> ID/EX
      if (load_use_hazard || flush_ifid) begin
        idex_valid     <= 0;
        idex_pc        <= 0;
        idex_rs1_val   <= 0;
        idex_rs2_val   <= 0;
        idex_imm       <= 0;
        idex_rd        <= 0;
        idex_rs1       <= 0;
        idex_rs2       <= 0;
        idex_f3        <= 0;
        idex_regwrite  <= 0;
        idex_is_load   <= 0;
        idex_is_store  <= 0;
        idex_is_branch <= 0;
        idex_is_jal    <= 0;
        idex_is_jalr   <= 0;
        idex_alu_pc    <= 0;
        idex_alu_imm   <= 0;
        idex_alu_op    <= ALU_ADD;
      end
      else begin
        idex_valid   <= ifid_valid && decode_legal;
        idex_pc      <= ifid_pc;
        idex_rs1_val <= rf_rd1;
        idex_rs2_val <= rf_rd2;
        idex_rs1     <= rs1_d;
        idex_rs2     <= rs2_d;
        idex_rd      <= rd_d;
        idex_f3      <= f3_d;

        idex_regwrite  <= 0;
        idex_is_load   <= 0;
        idex_is_store  <= 0;
        idex_is_branch <= 0;
        idex_is_jal    <= 0;
        idex_is_jalr   <= 0;
        idex_alu_pc    <= 0;
        idex_alu_imm   <= 0;
        idex_alu_op    <= ALU_ADD;
        idex_imm       <= imm_i_d;

        if (decode_legal) begin
        case (op_d)
          // R-type
          7'b0110011: begin
            idex_regwrite <= 1;
            case (f3_d)
              3'b000: begin
                if (f7_d == 7'b0100000) idex_alu_op <= ALU_SUB;
                else                     idex_alu_op <= ALU_ADD;
              end
              3'b111: idex_alu_op <= ALU_AND;
              3'b110: idex_alu_op <= ALU_OR;
              3'b100: idex_alu_op <= ALU_XOR;
              3'b001: idex_alu_op <= ALU_SLL;
              3'b101: begin
                if (f7_d == 7'b0100000) idex_alu_op <= ALU_SRA;
                else                     idex_alu_op <= ALU_SRL;
              end
              3'b010: idex_alu_op <= ALU_SLT;
              3'b011: idex_alu_op <= ALU_SLTU;
              default: illegal_insn <= 1;
            endcase
          end

          // I-type ALU
          7'b0010011: begin
            idex_regwrite <= 1;
            idex_alu_imm  <= 1;
            case (f3_d)
              3'b000: idex_alu_op <= ALU_ADD; // ADDI
              3'b111: idex_alu_op <= ALU_AND; // ANDI
              3'b110: idex_alu_op <= ALU_OR;  // ORI
              3'b100: idex_alu_op <= ALU_XOR; // XORI
              3'b010: idex_alu_op <= ALU_SLT; // SLTI
              3'b011: idex_alu_op <= ALU_SLTU;// SLTIU
              3'b001: idex_alu_op <= ALU_SLL; // SLLI
              3'b101: begin
                if (f7_d == 7'b0100000) idex_alu_op <= ALU_SRA; // SRAI
                else                     idex_alu_op <= ALU_SRL; // SRLI
              end
              default: illegal_insn <= 1;
            endcase
          end

          // Load
          7'b0000011: begin
            idex_regwrite <= 1;
            idex_is_load  <= 1;
            idex_alu_imm  <= 1;
            idex_alu_op   <= ALU_ADD;
          end

          // Store
          7'b0100011: begin
            idex_is_store <= 1;
            idex_alu_imm  <= 1;
            idex_alu_op   <= ALU_ADD;
            idex_imm      <= imm_s_d;
          end

          // Branch
          7'b1100011: begin
            idex_is_branch <= 1;
            idex_imm       <= imm_b_d;
            idex_alu_op    <= ALU_SUB;
          end

          // LUI adds the upper immediate to x0. AUIPC uses the current
          // instruction's PC as the ALU base and forwards the ALU result.
          7'h37, 7'h17: begin
            idex_regwrite <= 1;
            idex_rs1      <= 0;
            idex_rs1_val  <= 0;
            idex_alu_imm  <= 1;
            idex_alu_pc   <= (op_d == 7'h17);
            idex_imm      <= imm_u_d;
          end

          // JALR uses the forwarded rs1 and signed I immediate.
          7'h67: begin
            idex_regwrite <= 1;
            idex_is_jalr  <= 1;
            idex_alu_imm  <= 1;
          end

          // JAL
          7'b1101111: begin
            idex_regwrite <= 1;
            idex_is_jal   <= 1;
            idex_imm      <= imm_j_d;
          end

          // Bubble / empty
          7'b0000000: begin
          end

          default: begin
            illegal_insn <= 1;
          end
        endcase
        end else if(ifid_valid) illegal_insn <= 1;
      end

      // IF stage / IFID register
      if (flush_ifid) begin
        ifid_valid <= 0;
        ifid_pc    <= 0;
        ifid_instr <= NOP;
        pc         <= pc_next;
      end
      else if (load_use_hazard) begin
        pc         <= pc;
        ifid_pc    <= ifid_pc;
        ifid_instr <= ifid_instr;
      end
      else begin
        ifid_valid <= 1;
        ifid_pc    <= pc;
        ifid_instr <= instr_f;
        pc         <= pc_next;
      end
    end
  end

endmodule

