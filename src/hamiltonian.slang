struct Params { uint nx; uint ny; uint nz; uint p; };
[[vk::push_constant]] ConstantBuffer<Params> params;
[[vk::binding(0,0)]] RWStructuredBuffer<double> psi;
// Potential at every node, followed by the absorption rate at every node.
[[vk::binding(1,0)]] RWStructuredBuffer<double> potential;
[[vk::binding(2,0)]] RWStructuredBuffer<double> coefficients;
[[vk::binding(3,0)]] RWStructuredBuffer<double> result;
uint wrapi(int i, uint n) { return uint((i + int(n)) % int(n)); }
[numthreads(64,1,1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint nx = params.nx, ny = params.ny, nz = params.nz, p = params.p, total = nx*ny*nz;
    if (id.x >= nx || id.y >= ny || id.z >= nz) return;
    uint x = id.x, y = id.y, z = id.z;
    uint i = x+nx*(y+ny*z);
    double sr = 0.0L, si = 0.0L;
    for (uint axis = 0; axis < 3; ++axis) {
        uint pos = axis == 0 ? x : (axis == 1 ? y : z);
        uint n = axis == 0 ? nx : (axis == 1 ? ny : nz);
        uint t = pos % p;
        int lo = t == 0 ? -int(p) : -int(t);
        int hi = t == 0 ? int(p) : int(p-t);
        for (int o = lo; o <= hi; ++o) {
            uint shifted = wrapi(int(pos)+o, n);
            uint j = axis == 0 ? shifted+nx*(y+ny*z) :
                (axis == 1 ? x+nx*(shifted+ny*z) : x+nx*(y+ny*shifted));
            double c = 0.5L*coefficients[t*(2*p+1)+o+int(p)];
            sr += c*psi[j]; si += c*psi[total+j];
        }
    }
    double w = potential[total+i];
    result[i] = si + potential[i]*psi[total+i] - w*psi[i];
    result[total+i] = -(sr + potential[i]*psi[i]) - w*psi[total+i];
}
