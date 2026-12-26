"""Generate dependency-heavy RV32I-subset programs with a Python oracle."""
from pathlib import Path
import os
import random
import subprocess

ROOT=Path(__file__).resolve().parents[1]
MASK=(1<<32)-1
def signed(v): return v if v<1<<31 else v-(1<<32)
def addi(rd,rs,imm): return ((imm&4095)<<20)|(rs<<15)|(rd<<7)|0x13
def upper(op, rd, immediate):
    return (immediate << 12) | (rd << 7) | op

def jalr(rd, rs, offset):
    return ((offset & 4095) << 20) | (rs << 15) | (rd << 7) | 0x67

def branch(f3):
    # rs1=x1, rs2=x2, offset=8
    return (2<<20)|(1<<15)|(f3<<12)|(8<<7)|0x63

def execute(program, trace):
    regs=[0]*32; memory={}; pc=0; count=0
    terminal = (len(program) - 1) * 4
    while pc != terminal:
        if not (0 <= pc < terminal) or pc % 4:
            raise ValueError(f"invalid oracle PC {pc:#x}")
        ins=program[pc//4]; op=ins&127; rd=(ins>>7)&31; f3=(ins>>12)&7
        a=regs[(ins>>15)&31]; b=regs[(ins>>20)&31]; nxt=pc+4
        if op==0x13:
            imm=ins>>20; imm=imm-4096 if imm&2048 else imm
            regs[rd]=(a+imm)&MASK
        elif op in (0x17, 0x37):
            regs[rd] = ((ins & 0xfffff000) + (pc if op == 0x17 else 0)) & MASK
        elif op == 0x67 and f3 == 0:
            imm = ins >> 20
            if imm & 2048:
                imm -= 4096
            nxt = ((a + imm) & MASK) & ~1
            regs[rd] = pc + 4
        elif op == 0x23 and f3 == 2:
            offset = ((ins >> 25) << 5) | ((ins >> 7) & 31)
            memory[a + offset] = b
        elif op == 0x03 and f3 == 2:
            regs[rd] = memory[a + (ins >> 20)]
        elif op==0x33:
            sh=b&31
            if f3==0: val=a-b if ins>>30&1 else a+b
            elif f3==1: val=a<<sh
            elif f3==2: val=int(signed(a)<signed(b))
            elif f3==3: val=int(a<b)
            elif f3==4: val=a^b
            elif f3==5: val=signed(a)>>sh if ins>>30&1 else a>>sh
            elif f3==6: val=a|b
            else: val=a&b
            regs[rd]=val&MASK
        elif op==0x63:
            taken={0:a==b,1:a!=b,4:signed(a)<signed(b),5:signed(a)>=signed(b),6:a<b,7:a>=b}[f3]
            if taken: nxt=pc+8
        else: raise ValueError(hex(ins))
        regs[0]=0
        trace.append((pc, *regs[1:]))
        pc=nxt; count+=1
        if count>1000: raise RuntimeError('oracle failed to terminate')
    trace.append((terminal, *regs[1:]))
    return regs

def run_case(name,program,negative=False):
    program=program+[0x0000006f] # JAL x0,0 is the terminal sentinel
    trace=[]
    regs=execute(program,trace)
    (ROOT/'build/retire.trace').write_text(''.join(
        ' '.join(f'{v:08x}' for v in row)+'\n' for row in trace))
    if negative:
        # Change only the DUT stimulus. The second ADDI overwrites the bad x1.
        program[0]=addi(1,0,8)
    padded=program+[0x13]*(256-len(program))
    (ROOT/'build/oracle.hex').write_text(''.join(f'{i:08x}\n' for i in padded))
    (ROOT/'build/expected.hex').write_text(''.join(f'{i:08x}\n' for i in regs))
    def simulate(*flags):
        return subprocess.run(['vvp','build/oracle',f'+terminal={(len(program)-1)*4}',*flags],
                              cwd=ROOT,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=10)
    if negative:
        baseline=simulate()
        if baseline.returncode or 'PASS: full register state' not in baseline.stdout:
            raise RuntimeError(baseline.stdout)
    result=simulate('+check_trace')
    if negative:
        if not result.returncode or 'retire step=0 pc=00000000 x1 got=00000008 expected=00000007' not in result.stdout:
            raise RuntimeError(result.stdout)
        print('PASS: final state missed overwritten x1 error; trace caught step 0')
        return
    print(name,result.stdout.strip(),flush=True)
    if result.returncode or f"TRACE PASS: {len(trace)-1} instructions plus sentinel" not in result.stdout or 'PASS: full register state' not in result.stdout:
        raise RuntimeError(f'{name} failed')

def main():
    (ROOT/'build').mkdir(exist_ok=True)
    rtl = Path(os.environ.get('RV_ORACLE_RTL', ROOT / 'rtl'))
    src=[str(p) for p in rtl.glob('*.sv')]
    subprocess.run(['iverilog','-g2012','-s','tb_oracle','-o','build/oracle',*src,'tb/tb_oracle.sv'],cwd=ROOT,check=True)
    run_case("overwritten_x1",[addi(1,0,7),addi(1,0,9)],negative=True)
    # All six conditions, both outcomes, including signed/unsigned disagreement.
    conditions=[(0,1,1),(1,1,2),(4,-1,1),(5,1,-1),(6,1,-1),(7,-1,1)]
    for f3,a,b in conditions:
        for taken in (True,False):
            # Equality needs distinct/equal operands explicitly.
            aa,bb=((1,1) if (taken==(f3==0)) else (1,2)) if f3 in (0,1) else ((a,b) if taken else (b,a))
            run_case(f'branch_f3_{f3}_taken_{taken}',[addi(1,0,aa),addi(2,0,bb),branch(f3),addi(3,0,99),addi(4,0,7)])
    for gap in range(6):
        for source in (1,2):
            # Leave each result live through termination so overwrites cannot hide it.
            consumer=(1<<15 if source==1 else 1<<20)|(3<<7)|0x33
            run_case(f'dependency_gap_{gap}_rs{source}',[addi(1,0,73)]+[0x13]*gap+[consumer])
    run_case('jalr_mask_link_forward_flush', [
        addi(1, 0, 21), jalr(1, 1, -4), addi(2, 0, 99), addi(3, 0, 98),
        addi(4, 1, 0),
    ])
    run_case('load_to_jalr', [
        addi(6, 0, 25), (6 << 20) | (2 << 12) | 0x23,
        (2 << 12) | (5 << 7) | 0x03, jalr(7, 5, 0),
        addi(2, 0, 99), addi(3, 0, 98), addi(8, 7, 0),
    ])
    for seed in range(20):
        rng=random.Random(seed); program=[addi(i,0,rng.randrange(-2048,2048)) for i in range(1,16)]
        for _ in range(96):
            rd=rng.randrange(16); r1=rng.randrange(16); r2=rng.randrange(16)
            slot = rng.randrange(5)
            if slot == 0:
                ins = addi(rd, r1, rng.randrange(-2048, 2048))
            elif slot in (1, 2):
                ins = upper((0x17, 0x37)[slot - 1], rd, rng.randrange(1 << 20))
            else:
                f3=rng.randrange(8); f7=32 if f3 in (0,5) and rng.randrange(2) else 0
                ins=(f7<<25)|(r2<<20)|(r1<<15)|(f3<<12)|(rd<<7)|0x33
            program.append(ins)
        run_case(f'random_seed_{seed}',program)
    print('PASS: 12 branch + 12 dependency-distance + 2 JALR + 20 mixed arithmetic/upper-immediate programs')

if __name__=='__main__': main()
