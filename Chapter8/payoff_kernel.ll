target triple = "nvptx64-nvidia-cuda"
declare i32 @llvm.nvvm.read.ptx.sreg.tid.x()
declare i32 @llvm.nvvm.read.ptx.sreg.ctaid.x()
declare i32 @llvm.nvvm.read.ptx.sreg.ntid.x()
define double @payoff(double %s) {
  %d = fsub double %s, 100.0
  %m = call double @llvm.maxnum.f64(double %d, double 0.0)
  ret double %m
}
declare double @llvm.maxnum.f64(double, double)
define ptx_kernel void @payoff_kernel(ptr addrspace(1) %paths, ptr addrspace(1) %out, i32 %n) {
entry:
  %tid = call i32 @llvm.nvvm.read.ptx.sreg.tid.x()
  %bid = call i32 @llvm.nvvm.read.ptx.sreg.ctaid.x()
  %bdim = call i32 @llvm.nvvm.read.ptx.sreg.ntid.x()
  %t = mul i32 %bid, %bdim
  %i = add i32 %t, %tid
  %ok = icmp slt i32 %i, %n
  br i1 %ok, label %body, label %done
body:
  %p = getelementptr double, ptr addrspace(1) %paths, i32 %i
  %s = load double, ptr addrspace(1) %p
  %v = call double @payoff(double %s)
  %q = getelementptr double, ptr addrspace(1) %out, i32 %i
  store double %v, ptr addrspace(1) %q
  br label %done
done:
  ret void
}
