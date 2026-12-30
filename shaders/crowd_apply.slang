// Writes what changed into the places on the GPU, and what somebody wants to know about a view where the CPU can read it.
#include "crowd_common.slang"

struct Change {
    uint   place, unused0, unused1, unused2;
    Placed now, before;
    Paint  paint;
};

struct Chunk_Change {
    uint  chunk, unused0, unused1, unused2;
    Chunk value;
};

ConstantBuffer<uint4>            count;  // x: places, y: chunks, z: 1 when places of the last frame are kept
StructuredBuffer<Change>         changes;
StructuredBuffer<Chunk_Change>   chunk_changes;
RWStructuredBuffer<Placed>       placed;
RWStructuredBuffer<Placed>       before;
RWStructuredBuffer<Paint>        paints;
RWStructuredBuffer<Chunk>        chunks;

[shader("compute")]
[numthreads(64, 1, 1)]
void apply(uint3 id : SV_DispatchThreadID) {
    if (id.x < count.x) {
        Change c = changes[id.x];
        placed[c.place] = c.now;
        if (count.z != 0) before[c.place] = c.before;
        paints[c.place] = c.paint;
    }
    if (id.x < count.y) chunks[chunk_changes[id.x].chunk] = chunk_changes[id.x].value;
}
