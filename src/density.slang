struct Params { uint n; };
[[vk::push_constant]] ConstantBuffer<Params> params;
[[vk::binding(0,0)]] RWStructuredBuffer<double> psi;
[[vk::binding(1,0)]] RWStructuredBuffer<double> density;
// Launched on the same 3D grid as hamiltonian.slang, so no group count grows like n^3.
[numthreads(64,1,1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint n = params.n, total = n*n*n;
    if (id.x >= n || id.y >= n || id.z >= n) return;
    uint i = id.x+n*(id.y+n*id.z);
    density[i] = psi[i]*psi[i] + psi[total+i]*psi[total+i];
}
