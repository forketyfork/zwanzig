// Flags built from flags must not make the guard check exponential; a chain that proves nothing is reported.
// EXPECT: line=45 rule=optional-unwrap message=forced optional unwrap
pub fn chain(a: ?u8, other: bool) u8 {
    const f0 = other;
    const f1 = f0 or f0;
    const f2 = f1 or f1;
    const f3 = f2 or f2;
    const f4 = f3 or f3;
    const f5 = f4 or f4;
    const f6 = f5 or f5;
    const f7 = f6 or f6;
    const f8 = f7 or f7;
    const f9 = f8 or f8;
    const f10 = f9 or f9;
    const f11 = f10 or f10;
    const f12 = f11 or f11;
    const f13 = f12 or f12;
    const f14 = f13 or f13;
    const f15 = f14 or f14;
    const f16 = f15 or f15;
    const f17 = f16 or f16;
    const f18 = f17 or f17;
    const f19 = f18 or f18;
    const f20 = f19 or f19;
    const f21 = f20 or f20;
    const f22 = f21 or f21;
    const f23 = f22 or f22;
    const f24 = f23 or f23;
    const f25 = f24 or f24;
    const f26 = f25 or f25;
    const f27 = f26 or f26;
    const f28 = f27 or f27;
    const f29 = f28 or f28;
    const f30 = f29 or f29;
    const f31 = f30 or f30;
    const f32 = f31 or f31;
    const f33 = f32 or f32;
    const f34 = f33 or f33;
    const f35 = f34 or f34;
    const f36 = f35 or f35;
    const f37 = f36 or f36;
    const f38 = f37 or f37;
    const f39 = f38 or f38;
    const f40 = f39 or f39;
    if (f40) return a.?;
    return 0;
}
