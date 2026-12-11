module hazard_formal;
  (* anyconst *) wire [6:0] opcode;
  (* anyconst *) wire in_ex_load;
  (* anyconst *) wire [4:0] producer, source_a, source_b;
  wire uses_b, hazard;

  hazard_detection_unit dut (
    .op_d(opcode), .idex_is_load(in_ex_load), .idex_rd(producer),
    .rs1_d(source_a), .rs2_d(source_b), .id_uses_rs2(uses_b),
    .load_use_hazard(hazard)
  );

  reg expected;
  always @* begin
    expected = 0;
    if (in_ex_load && producer != 0) begin
      case (opcode)
        7'h33, 7'h23, 7'h63: expected = producer == source_a || producer == source_b;
        7'h13, 7'h03, 7'h67: expected = producer == source_a;
        default: expected = 0;
      endcase
    end
    assert (hazard == expected);
    assert (uses_b == (opcode == 7'h33 || opcode == 7'h23 || opcode == 7'h63));
  end
endmodule
