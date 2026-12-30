// Copies the numbers of a view to where the CPU reads them some frames later, so nothing waits.
#include "crowd_common.slang"

ConstantBuffer<uint4>    where;  // x: first word to write to
StructuredBuffer<uint>   state;
RWStructuredBuffer<uint> told;

[shader("compute")]
[numthreads(1, 1, 1)]
void tell() {
    for (uint i = 0; i < STATS; i++) told[where.x + i] = state[TOTAL + i];
}
