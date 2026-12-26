`timescale 1ns/1ps
module tb_oracle;
  reg clk=0,rst=1;
  always #5 clk=~clk;
  wire [31:0] pc,x10;
  wire illegal;
  core_pipe5 #(.IMEM_WORDS(256),.IMEM_HEX("build/oracle.hex")) dut(.clk(clk),.rst(rst),.pc(pc),.illegal_insn(illegal),.dbg_x10(x10));
  reg [31:0] expected[0:31];
  integer terminal,i;
  integer trace_fd, step=0, lane, fields;
  reg [31:0] ref_pc, ref_value;
  initial begin : trace_check
  if ($test$plusargs("check_trace")) begin
    trace_fd=$fopen("build/retire.trace","r");
    if (!trace_fd) $fatal(1,"missing retirement trace");
    wait(!rst);
    forever begin
      @(negedge clk);
      #1; // Register file writes on the falling edge. Sample after NBA.
      if (dut.memwb_valid) begin
        fields=$fscanf(trace_fd,"%h",ref_pc);
        if (fields!=1 || dut.memwb_pc !== ref_pc)
          $fatal(1,"retire step=%0d pc=%h expected=%h",step,dut.memwb_pc,ref_pc);
        for(lane=1;lane<32;lane=lane+1) begin
          fields=$fscanf(trace_fd,"%h",ref_value);
          if (fields!=1 || dut.u_rf.regs[lane] !== ref_value)
            $fatal(1,"retire step=%0d pc=%h x%0d got=%h expected=%h",
                   step,ref_pc,lane,dut.u_rf.regs[lane],ref_value);
        end
        if (ref_pc==terminal) begin
          fields=$fgetc(trace_fd);
          while (fields==10 || fields==13 || fields==32 || fields==9)
            fields=$fgetc(trace_fd);
          if (fields!=-1) $fatal(1,"extra retirement trace data");
          $fclose(trace_fd);
          $display("TRACE PASS: %0d instructions plus sentinel",step);
          disable trace_check;
        end
        step=step+1;
      end
    end
  end
  end
  initial begin
    if(!$value$plusargs("terminal=%d",terminal)) $fatal(1,"terminal missing");
    $readmemh("build/expected.hex",expected);
    repeat(3) @(negedge clk); rst=0;
    do begin
      @(negedge clk);
      if(illegal) $fatal(1,"unexpected illegal");
    end while(!(dut.memwb_valid && dut.memwb_pc==terminal));
    repeat(2) @(negedge clk); #1;
    for(i=1;i<32;i=i+1)
      if(dut.u_rf.regs[i] !== expected[i])
        $fatal(1,"x%0d got=%h expected=%h",i,dut.u_rf.regs[i],expected[i]);
    $display("PASS: full register state"); $finish;
  end
  // Sample the control decision before the edge and check its effect
  // after the pipeline registers update.
  always @(posedge clk) begin
    if (!rst) begin
      if (dut.flush_ifid) begin
        automatic_check_redirect(dut.pc_next);
      end else if (dut.load_use_hazard) begin
        automatic_check_stall(pc, dut.ifid_pc, dut.ifid_instr);
      end
    end
  end

  task automatic automatic_check_redirect(input reg [31:0] target);
    #1;
    if (pc !== target || dut.ifid_valid || dut.idex_valid ||
        dut.idex_regwrite || dut.idex_is_store)
      $fatal(1,"redirect failed to squash younger stages");
  endtask

  task automatic automatic_check_stall(input reg [31:0] held_pc, held_id_pc, held_insn);
    #1;
    if (pc !== held_pc || dut.ifid_pc !== held_id_pc ||
        dut.ifid_instr !== held_insn || !dut.ifid_valid || dut.idex_valid ||
        dut.idex_regwrite || dut.idex_is_store || !dut.exmem_is_load)
      $fatal(1,"load-use interlock failed to hold decode and advance load");
  endtask

  initial begin #20000; $fatal(1,"oracle watchdog"); end
endmodule
