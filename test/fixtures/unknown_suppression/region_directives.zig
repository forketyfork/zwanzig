// EXPECT: line=3 col=21 rule=unknown-suppression message='unused-declaration'
// EXPECT: line=5 col=20 rule=unknown-suppression message='unused-declaration'
// zwanzig-disable: unused-declaration
const a = 1;
// zwanzig-enable: unused-declaration
const b = 2;
