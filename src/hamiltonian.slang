struct Params { uint n; uint p; };
[[vk::push_constant]] ConstantBuffer<Params> params;
[[vk::binding(0,0)]] RWStructuredBuffer<double> psi;
[[vk::binding(1,0)]] RWStructuredBuffer<double> potential;
[[vk::binding(2,0)]] RWStructuredBuffer<double> coefficients;
[[vk::binding(3,0)]] RWStructuredBuffer<double> result;
uint wrapi(int i) { return uint((i + int(params.n)) % int(params.n)); }
[numthreads(64,1,1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint n = params.n, p = params.p, total = n*n*n;
    if (id.x >= n || id.y >= n || id.z >= n) return;
    uint x = id.x, y = id.y, z = id.z;
    uint i = x+n*(y+n*z);
    double sr = 0.0L, si = 0.0L;
    for (uint axis = 0; axis < 3; ++axis) {
        uint pos = axis == 0 ? x : (axis == 1 ? y : z);
        uint t = pos % p;
        int lo = t == 0 ? -int(p) : -int(t);
        int hi = t == 0 ? int(p) : int(p-t);
        for (int o = lo; o <= hi; ++o) {
            uint shifted = wrapi(int(pos)+o);
            uint j = axis == 0 ? shifted+n*(y+n*z) :
                (axis == 1 ? x+n*(shifted+n*z) : x+n*(y+n*shifted));
            double c = 0.5L*coefficients[t*(2*p+1)+o+int(p)];
            sr += c*psi[j]; si += c*psi[total+j];
        }
    }
    result[i] = si + potential[i]*psi[total+i];
    result[total+i] = -(sr + potential[i]*psi[i]);
}
