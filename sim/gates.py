import random
class Net:
    def __init__(s,n): s.n=n; s.g=[]; s.nots={}
    def inp(s,i): return 2+i
    def nand(s,a,b): s.g.append((a,b)); return 1+s.n+len(s.g)
    def NOT(s,a):
        if a not in s.nots: s.nots[a]=s.nand(a,a)
        return s.nots[a]
    def AND(s,a,b): return s.NOT(s.nand(a,b))
    def OR(s,a,b): return s.nand(s.NOT(a),s.NOT(b))
    def XOR(s,a,b): n=s.nand(a,b); return s.nand(s.nand(a,n),s.nand(b,n))
    def MUX(s,sel,a1,a0): return s.nand(s.nand(sel,a1),s.nand(s.NOT(sel),a0))
    def sim(s,bits):
        sig=[0,1]+bits
        for a,b in s.g: sig.append(1-(sig[a]&sig[b]))
        return sig
def muxtree(net,sel,items):  # items list of signals, len 2^k
    lvl=items
    for b in sel:
        lvl=[net.MUX(b,lvl[i+1],lvl[i]) for i in range(0,len(lvl),2)]
    return lvl[0]
def sat(net,c1,c0,up):  # 2-bit saturating counter step
    # up: inc unless 11; down: dec unless 00
    inc0=net.OR(net.AND(net.NOT(c0),net.NOT(net.AND(c1,c0))), net.AND(c1,c0)) # inc: 00->01,01->10,10->11,11->11
    inc1=net.OR(c1,c0)
    dec1=net.AND(c1,c0)       # 11->10,10->01,01->00,00->00
    dec0=net.AND(c1,net.NOT(c0))
    return net.MUX(up,inc1,dec1), net.MUX(up,inc0,dec0)

def build(nmoves, update):
    # inputs: hist 6 bits, counters nmoves*64*2 bits, actual move 2 bits
    C=nmoves*64*2; n=6+C+2; net=Net(n)
    hist=[net.inp(i) for i in range(6)]
    cnt=[net.inp(6+i) for i in range(C)]
    mv=[net.inp(6+C),net.inp(7+C)]
    outs=[]
    sel=[]
    for m in range(nmoves):
        base=m*128
        c0=muxtree(net,hist,[cnt[base+2*p] for p in range(64)])
        c1=muxtree(net,hist,[cnt[base+2*p+1] for p in range(64)])
        sel.append((c1,c0))
    if nmoves==1:
        outs=[sel[0][0]]
    else: # argmax of 4 two-bit values (tournament, ties -> lower idx)
        def ge(a,b): # a>=b for 2-bit
            a1,a0=a;b1,b0=b
            gt1=net.AND(a1,net.NOT(b1)); eq1=net.NOT(net.XOR(a1,b1))
            ge0=net.OR(a0,net.NOT(b0))
            return net.OR(gt1,net.AND(eq1,ge0))
        def pick(x,y,ix,iy):
            g=ge(x,y)
            return (net.MUX(g,x[0],y[0]),net.MUX(g,x[1],y[1])), [net.MUX(g,ix[k],iy[k]) for k in range(len(ix))]
        z=0;o=1
        A,ia=pick(sel[0],sel[1],[z],[o]); B,ib=pick(sel[2],sel[3],[z],[o])
        g=ge(A,B)
        outs=[net.MUX(g,ia[0],ib[0]), net.NOT(g)]  # idx bits
    if update:
        # decode hist -> 64 one-hot
        dec=[]
        for p in range(64):
            t=None
            for k in range(6):
                b=hist[k] if (p>>k)&1 else net.NOT(hist[k])
                t=b if t is None else net.AND(t,b)
            dec.append(t)
        mvd=[net.AND(net.NOT(mv[1]),net.NOT(mv[0])),net.AND(net.NOT(mv[1]),mv[0]),net.AND(mv[1],net.NOT(mv[0])),net.AND(mv[1],mv[0])] if nmoves==4 else [mv[0]]
        for m in range(nmoves):
            for p in range(64):
                c0=cnt[m*128+2*p]; c1=cnt[m*128+2*p+1]
                up=mvd[m] if nmoves==4 else mv[0]
                n1,n0=sat(net,c1,c0,up)
                outs+= [net.MUX(dec[p],n1,c1), net.MUX(dec[p],n0,c0)]
        # new history: shift in move
        outs+= hist[2:]+mv
    return net,outs
if __name__ == '__main__':
    for nm in (1,4):
        for up in (False,True):
            net,o=build(nm,up)
            print(f"moves={nm} update={up}: inputs={net.n} outputs={len(o)} gates={len(net.g)} est_gas@2.4k={len(net.g)*2400/1e6:.2f}M")
    random.seed(1); bad=0
    net,o=build(4,True)
    for t in range(300):
        bits=[random.randint(0,1) for _ in range(net.n)]
        s=net.sim(bits)
        h=sum(bits[k]<<k for k in range(6)); C=4*128
        vals=[bits[6+m*128+2*h]+2*bits[6+m*128+2*h+1] for m in range(4)]
        want=max(range(4),key=lambda m:(vals[m],-m))
        got=s[o[0]]+2*s[o[1]]
        mv=bits[6+C]+2*bits[7+C]
        v=vals[mv]; nv=min(v+1,3); 
        # check counter of actual move updated, others decremented
        ok=True
        for m in range(4):
            vv=vals[m]; exp=min(vv+1,3) if m==mv else max(vv-1,0)
            idx=2+2*(m*64+h)
            g=s[o[idx]]*2+s[o[idx+1]]
            if g!=exp: ok=False
        if got!=want or not ok: bad+=1
    print("mismatches",bad)
