# Compress Dia's DenseGeneral layers in memory, one at a time.
import mlx.core as mx, mlx.nn as nn
from mlx_audio.tts.models.dia.layers import DenseGeneral
class Small(nn.Module):
    def __init__(self,w,k,bits):
        super().__init__(); self.k=k; self.out=w.shape[k:]; self.bits=bits; n=1
        for v in w.shape[:k]: n*=v
        self.n=n; self.w,self.s,self.b=mx.quantize(w.reshape(n,-1).T.astype(mx.float32),group_size=64,bits=bits); self.s=self.s.astype(mx.float16); self.b=self.b.astype(mx.float16); mx.eval(self.w,self.s,self.b)
    def __call__(self,x):
        y=mx.quantized_matmul(x.reshape(*x.shape[:x.ndim-self.k],self.n),self.w,self.s,self.b,transpose=True,group_size=64,bits=self.bits)
        return y.reshape(*y.shape[:-1],*self.out).astype(mx.float16)
def shrink(model,weights,bits=8,check=False):
    worst=0
    def walk(m,path):
        nonlocal worst
        for name,c in list(m.children().items()):
            for i,(sub,label) in enumerate([(c,name)] if isinstance(c,nn.Module) else [(x,f"{name}.{i}") for i,x in enumerate(c)] if isinstance(c,list) else []):
                p=path+label
                if isinstance(sub,DenseGeneral):
                    w=weights.pop(p+".weight"); assert tuple(a%9 if a>=0 else a for a in sub.axis)==tuple(range(-len(sub.axis),0)),sub.axis
                    q=Small(w,len(sub.axis),bits)
                    if check:
                        x=mx.random.normal((1,3,*w.shape[:q.k])).astype(mx.float16); sub.weight=w; a=sub(x).astype(mx.float32); b=q(x).astype(mx.float32); assert a.shape==b.shape; worst=max(worst,float(mx.linalg.norm(a-b)/mx.linalg.norm(a)))
                    if isinstance(c,list): c[int(label.split(".")[-1])]=q
                    else: setattr(m,name,q)
                    del w; mx.clear_cache()
                else: walk(sub,p+".")
    walk(model,""); model.load_weights(list(weights.items()),strict=False); mx.eval(model.parameters()); return worst,[k for k in weights]
