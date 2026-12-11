# 5-Stage Pipeline Plan (RV32I subset)

Stages:
1) IF:  PC -> IMEM fetch, compute PC+4
2) ID:  decode, regfile read, imm gen
3) EX:  ALU ops, branch compare/target, effective addr calc
4) MEM: data memory access for LW/SW
5) WB:  write result back to regfile

Pipeline registers:
- IF/ID: pc_if, instr_if
- ID/EX: pc_id, rs1_val, rs2_val, rd, imm, control signals
- EX/MEM: alu_res, rs2_val_fwd(for store), rd, control
- MEM/WB: wb_data, rd, control

Initial hazard policy (v0):
- Stall on load-use hazard (LW followed by dependent op)
- Forwarding for ALU results:
  - EX/MEM -> EX
  - MEM/WB -> EX
- Branch resolved in EX:
  - If taken: flush IF/ID and ID/EX, set PC to target

## Upper immediates and indirect jumps

LUI and AUIPC put the upper immediate on the ALU B input. LUI uses zero for A, and AUIPC uses the instruction's own ID/EX PC. Their normal ALU results follow the existing forwarding path. JALR adds a sign-extended immediate to the forwarded rs1, clears target bit zero, and uses the JAL redirect/squash path while writing PC+4. This core expects a four-byte aligned target. The interlock uses opcode source participation so upper-immediate fields never masquerade as register dependencies.
