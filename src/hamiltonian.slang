// One stage of the time integration: result = base + scale * f(psi), where
// f(psi) = -i H psi - W psi is the right-hand side. Adding the base here instead of in a
// separate vector operation saves passes over memory, which is what limits the speed.
//
// Vectors hold the real parts of all nodes, then the imaginary parts, with x fastest. Each
// double4 holds the 4 nodes that an order-4 element owns along x.
//
// result may be the same buffer as base, because every value written to result depends on the base
// value at the same place. It must not be the same buffer as psi.
struct Params { uint elements_x; uint ny; uint nz; uint padding; double scale; };
[[vk::push_constant]] ConstantBuffer<Params> params;
[[vk::binding(0,0)]] StructuredBuffer<double4> psi;
// Potential at every node, followed by the absorption rate at every node.
[[vk::binding(1,0)]] StructuredBuffer<double4> potential;
// Kinetic-energy weights: 9 for each of the 4 node positions in an element.
[[vk::binding(2,0)]] StructuredBuffer<double> weights;
[[vk::binding(3,0)]] StructuredBuffer<double4> base;
[[vk::binding(4,0)]] RWStructuredBuffer<double4> result;

// Weight of the node at `offset` for a node at position t in its element.
double weight(uint t, int offset) { return weights[t*9 + 4 + offset]; }

// a * b + c for each component
double4 mad4(double4 a, double4 b, double4 c) {
    return double4(fma(a.x,b.x,c.x), fma(a.y,b.y,c.y), fma(a.z,b.z,c.z), fma(a.w,b.w,c.w));
}
double4 mad4(double a, double4 b, double4 c) { return mad4(double4(a,a,a,a), b, c); }

// Couplings along x, except of each node to itself. The first node of an element also belongs
// to the element on its left, and all nodes couple to the first node of the element on the right.
double4 coupleX(double4 left, double4 u, double right) {
    double4 s;
    s.x = weight(0,-4)*left.x;
    s.x = fma(weight(0,-3), left.y, s.x);
    s.x = fma(weight(0,-2), left.z, s.x);
    s.x = fma(weight(0,-1), left.w, s.x);
    s.x = fma(weight(0,1), u.y, s.x);
    s.x = fma(weight(0,2), u.z, s.x);
    s.x = fma(weight(0,3), u.w, s.x);
    s.x = fma(weight(0,4), right, s.x);

    s.y = weight(1,-1)*u.x;
    s.y = fma(weight(1,1), u.z, s.y);
    s.y = fma(weight(1,2), u.w, s.y);
    s.y = fma(weight(1,3), right, s.y);

    s.z = weight(2,-2)*u.x;
    s.z = fma(weight(2,-1), u.y, s.z);
    s.z = fma(weight(2,1), u.w, s.z);
    s.z = fma(weight(2,2), right, s.z);

    s.w = weight(3,-3)*u.x;
    s.w = fma(weight(3,-2), u.y, s.w);
    s.w = fma(weight(3,-1), u.z, s.w);
    s.w = fma(weight(3,1), right, s.w);
    return s;
}

// Adds the couplings along y (stride 1 row) or z (stride ny rows), except of each node to itself.
void coupleRows(uint e, uint pos, uint n, uint first_row, uint stride, uint total, inout double4 re, inout double4 im) {
    uint t = pos & 3;
    int low = t == 0 ? -4 : -int(t);
    int high = t == 0 ? 4 : 4 - int(t);
    [loop] for (int offset = low; offset <= high; ++offset) {
        if (offset == 0) continue;
        int other = int(pos) + offset;
        if (other < 0) other += int(n);
        if (other >= int(n)) other -= int(n);
        uint j = e + params.elements_x*(first_row + stride*uint(other));
        double w = weight(t, offset);
        re = mad4(w, psi[j], re);
        im = mad4(w, psi[total+j], im);
    }
}

// Each thread computes one element's 4 nodes along x. A workgroup covers 16 elements in 4 rows that are
// 4 nodes apart in y, so that all its threads take the same branches. The group's z index
// counts blocks of 16 rows in y, and its y index runs through all z planes of a block before the
// next block starts: the 9 planes needed at a time then fit in the cache.
[numthreads(16,4,1)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint e = group.x*16 + local.x;
    uint y = group.z*16 + local.y*4 + (group.y & 3);
    uint z = group.y / 4;
    if (e >= params.elements_x || y >= params.ny || z >= params.nz) return;

    uint row = params.elements_x*(y + params.ny*z);
    uint total = params.elements_x*params.ny*params.nz;
    uint i = row + e;
    uint left = row + (e == 0 ? params.elements_x : e) - 1;
    uint right = row + (e == params.elements_x - 1 ? 0 : e + 1);
    double4 re = psi[i], im = psi[total+i];

    double4 h_re = coupleX(psi[left], re, psi[right].x);
    double4 h_im = coupleX(psi[total+left], im, psi[total+right].x);
    coupleRows(e, y, params.ny, params.ny*z, 1, total, h_re, h_im);
    coupleRows(e, z, params.nz, y, params.ny, total, h_re, h_im);

    double yz = weight(y & 3, 0) + weight(z & 3, 0);
    double4 diagonal = potential[i] + double4(weight(0,0) + yz, weight(1,0) + yz, weight(2,0) + yz, weight(3,0) + yz);
    double4 loss = potential[total+i];
    double4 f_re = mad4(-loss, re, mad4(diagonal, im, h_im));
    double4 f_im = -mad4(loss, im, mad4(diagonal, re, h_re));
    result[i] = mad4(params.scale, f_re, base[i]);
    result[total+i] = mad4(params.scale, f_im, base[total+i]);
}
