// EXPECT: none
const Reader = struct {
    pos: u32,
    fn next(self: *Reader) u32 {
        self.pos += 1;
        return self.pos;
    }
};
const Registers = struct { status: u32 };

fn calls(r: *Reader) bool {
    return r.next() == r.next();
}

fn callBetween(r: *Reader) bool {
    return r.pos == 1 or r.next() == 5 or r.pos == 1;
}

fn volatileReads(p: *volatile u32, regs: *volatile Registers) bool {
    p.* = p.*;
    regs.status = regs.status;
    return p.* == p.* and regs.status == regs.status;
}

fn atomicReads(p: *u32) bool {
    return @atomicLoad(u32, p, .seq_cst) == @atomicLoad(u32, p, .seq_cst);
}

fn chain(r: *Reader) u32 {
    if (r.pos == 1) return 1 else if (r.next() == 2) return 2 else if (r.pos == 1) return 3;
    return 0;
}

const RegistersPtr = *volatile Registers;
const Word = *volatile u32;
const MaybeWord = ?Word;

fn volatileAliases(regs: RegistersPtr, p: Word, maybe: MaybeWord) void {
    regs.status = regs.status;
    p.* = p.*;
    maybe.?.* = maybe.?.*;
}

fn volatileField(regs: *volatile Registers) void {
    @field(regs, "status") = @field(regs, "status");
}
