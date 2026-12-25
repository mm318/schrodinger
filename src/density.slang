struct Params { uint nx; uint ny; uint nz; };
[[vk::push_constant]] ConstantBuffer<Params> params;
[[vk::binding(0,0)]] RWStructuredBuffer<double> psi;
[[vk::binding(1,0)]] RWStructuredBuffer<double> density;
// Launched on the same 3D grid as hamiltonian.slang, so no group count grows with the total node count.
[numthreads(64,1,1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint nx = params.nx, ny = params.ny, nz = params.nz, total = nx*ny*nz;
    if (id.x >= nx || id.y >= ny || id.z >= nz) return;
    uint i = id.x+nx*(id.y+ny*id.z);
    density[i] = psi[i]*psi[i] + psi[total+i]*psi[total+i];
}
