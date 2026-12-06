# LLVM Kaleidoscope 教程精读 · 第 8 章：生成目标文件

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 8 章标签页（2026-12-05）。运行结果来自本文件夹的 `toy.cpp`，在 LLVM 20 上编译（`setTargetTriple` 和 `createTargetMachine` 两处改成了传字符串，以适配 LLVM 20 的 API）。同一文件夹里的 `main.cpp` 是链接用的 C++ 驱动程序，`payoff_kernel.ll` 是文末 GPU kernel 的示例 IR。

## 第 8 章概览：从 JIT 换成「提前编译」

前面几章都是 JIT：输入一个函数，当场编译、当场执行。第 8 章换了一种用法：把所有输入的函数编译成一个**目标文件**（`output.o`），再和普通的 C++ 程序链接在一起。这就是「提前编译」（AOT）。

这一章的关键词是 **target**（目标）。JIT 时目标自动就是本机，生成目标文件时则要明确告诉 LLVM：生成哪种 CPU、哪种操作系统的机器码。教程选的是本机，但只要换一个字符串，同样的代码就能生成别的平台的代码，这叫**交叉编译**。

**这一章对你们的项目很关键**：GPU 对 LLVM 来说就是另一个 target。用本文件夹的 `toy.cpp`，只改四处（target triple 换成 NVPTX、CPU 换成 `sm_80`、输出文件名和类型换成汇编），就生成了一段真实的 GPU 代码（PTX），见「实际运行」一节。

讲解参考 [官方第 8 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl08.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

## 8.2–8.3 选择目标

和 JIT 版本不同，这一章的 `main()` 先让 `MainLoop` 把所有输入都生成到同一个模块里，输入结束（按 Ctrl-D）后，再把整个模块编译成目标文件。

### ① 初始化所有后端

```cpp
  InitializeAllTargetInfos();    // 以前只初始化本机（InitializeNativeTarget）
  InitializeAllTargets();        // 现在把 LLVM 编译进来的所有后端都初始化
  InitializeAllTargetMCs();      // MC = Machine Code，生成机器码的部分
  InitializeAllAsmParsers();
  InitializeAllAsmPrinters();    // 输出汇编或目标文件要用到
```

一个 LLVM 可以同时包含很多后端。我这边的 LLVM 20 编译进了 AArch64、X86、NVPTX、AMDGPU、RISCV、WebAssembly 等二十多个，可以用 `llvm-config --targets-built` 查看。Mac 上的 Homebrew LLVM 也可以这样确认有没有 NVPTX。

### ② target triple：用一个字符串描述目标平台

```cpp
  auto TargetTriple = sys::getDefaultTargetTriple();       // 本机的 triple
  TheModule->setTargetTriple(Triple(TargetTriple));        // 记在模块上
```

triple（三元组）的格式大致是 `架构-厂商-系统`：

| triple | 含义 |
| --- | --- |
| `arm64-apple-darwin24.0.0` | Apple Silicon Mac（类似这样，版本号因系统而异） |
| `x86_64-pc-linux-gnu` | x86 Linux |
| `nvptx64-nvidia-cuda` | NVIDIA GPU（64 位地址） |
| `amdgcn-amd-amdhsa` | AMD GPU |

### ③ Target 和 TargetMachine

```cpp
  std::string Error;
  // 按 triple 在注册表里找对应的后端
  auto Target = TargetRegistry::lookupTarget(TheModule->getTargetTriple(), Error);
  if (!Target) {                 // 找不到：多半是忘了初始化，或者 triple 写错了
    errs() << Error;
    return 1;
  }

  auto CPU = "generic";          // 具体的 CPU 型号；generic = 不依赖任何特定型号
  auto Features = "";            // 额外的指令集特性，比如 "+avx2"

  TargetOptions opt;
  auto TheTargetMachine = Target->createTargetMachine(
      Triple(TargetTriple), CPU, Features, opt, Reloc::PIC_);   // PIC：生成位置无关代码
```

- **Target** 是「一个后端」，比如 X86 后端、NVPTX 后端。
- **TargetMachine** 是「后端 + 具体配置」：哪个 CPU 型号、启用哪些指令集特性、生成什么样的代码。后面生成机器码都靠它。
- **CPU 和 Features 的权衡**：选 `generic`，生成的代码能在任何同架构的机器上运行，但用不到新指令；选具体型号，代码更快，但可能在老机器上跑不了。GPU 上也一样：CPU 对应的是 `sm_80`（A100）、`sm_90`（H100）这样的计算能力版本。

## 8.4–8.5 配置模块并生成目标文件

### ④ 数据布局

```cpp
  TheModule->setDataLayout(TheTargetMachine->createDataLayout());
```

数据布局描述目标平台上各种类型的大小和对齐方式，比如指针是 8 字节还是 4 字节。优化器和后端都依赖它。第 4 章的 `TheModule->setDataLayout(TheJIT->getDataLayout())` 是同一件事，只是从 JIT 那里取。

按理说应该在生成 IR **之前**就设置好 triple 和数据布局，这样优化器从一开始就知道目标平台的特点。教程为了简单，放在了最后。

### ⑤ 打开输出文件

```cpp
  auto Filename = "output.o";
  std::error_code EC;
  raw_fd_ostream dest(Filename, EC, sys::fs::OF_None);   // LLVM 自己的文件输出流
  if (EC) {
    errs() << "Could not open file: " << EC.message();
    return 1;
  }
```

这里的错误处理风格：构造函数不抛异常，而是通过一个引用参数 `EC` 把错误带出来。LLVM 不用 C++ 异常，第 4 章的 `Expected<T>` 是另一种写法。

### ⑥ 生成目标文件

```cpp
  legacy::PassManager pass;                         // 旧版 pass manager，后端代码生成目前还用它
  auto FileType = CodeGenFileType::ObjectFile;      // 生成目标文件；换成 AssemblyFile 就是汇编

  // 让 TargetMachine 往 pass manager 里加入「IR → 机器码」的所有步骤
  if (TheTargetMachine->addPassesToEmitFile(pass, dest, nullptr, FileType)) {
    errs() << "TheTargetMachine can't emit a file of this type";
    return 1;
  }

  pass.run(*TheModule);                             // 真正执行：指令选择、寄存器分配、输出
  dest.flush();
  outs() << "Wrote " << Filename << "\n";
```

`addPassesToEmitFile` 这一句背后是整个后端：指令选择（把 IR 指令映射到具体 CPU 的指令）、指令调度、寄存器分配、生成汇编或二进制。前端只需要调用这一个函数。

### 要点和扩展

- **两套 pass manager**：第 4 章用的是新版 pass manager（优化 IR），这里用的是旧版 `legacy::PassManager`（生成机器码）。LLVM 的优化部分已经迁移到新版，后端代码生成还在用旧版，所以两者会同时出现。
- **本章没有优化 pass**：第 8 章的代码把优化器去掉了，打印出来的 IR 里可以看到 alloca/load/store 都还在。不过后端在默认优化级别下生成机器码时，还是会做一部分优化，下一节的 PTX 里就看不到这些内存操作了。

## 8.6 实际运行

### 1. 生成本机目标文件，和 C++ 链接

编译 toy 时链接的库变成了 `--libs all`（要用到所有后端），在 `Chapter8` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs all) -o toy
```

输入一个函数，然后按 Ctrl-D 结束输入：

```
ready> def average(x y) (x + y) * 0.5;
Read function definition:define double @average(double %x, double %y) {
entry:
  %y2 = alloca double, align 8          ; 没有优化器，alloca 都还在
  %x1 = alloca double, align 8
  store double %x, ptr %x1, align 8
  store double %y, ptr %y2, align 8
  %x3 = load double, ptr %x1, align 8
  %y4 = load double, ptr %y2, align 8
  %addtmp = fadd double %x3, %y4
  %multmp = fmul double %addtmp, 5.000000e-01
  ret double %multmp
}
Wrote output.o
```

生成的 `output.o` 里有一个叫 `average` 的函数符号（可以用 `nm output.o` 查看）。本文件夹里的 `main.cpp` 调用它：

```cpp
// main.cpp
#include <iostream>

extern "C" {
    double average(double, double);   // 声明：这个函数在别处定义，按 C 规则命名
}

int main() {
    std::cout << "average of 3.0 and 4.0: " << average(3.0, 4.0) << std::endl;
}
```

```bash
clang++ main.cpp output.o -o main
./main
```

```
average of 3.0 and 4.0: 3.5
```

用 Kaleidoscope 写的函数，和一个普通的 C++ 函数完全一样地被链接、调用了。这里的 `extern "C"` 和第 4 章 `putchard` 的是反过来的：那时是 Kaleidoscope 调用 C++，现在是 C++ 调用 Kaleidoscope。

### 2. 换一个 target：生成 GPU 代码（PTX）

在 `toy.cpp` 的副本里只改四行：

```cpp
std::string TargetTriple = "nvptx64-nvidia-cuda";   // 原来是 sys::getDefaultTargetTriple()
auto CPU = "sm_80";                                  // 原来是 "generic"；sm_80 对应 A100
auto Filename = "output.ptx";                        // 原来是 "output.o"
auto FileType = CodeGenFileType::AssemblyFile;       // 原来是 ObjectFile；PTX 是文本格式的汇编
```

同样输入 `def average(x y) (x + y) * 0.5;`，得到的 `output.ptx` 是：

```
//
// Generated by LLVM NVPTX Back-End
//

.version 7.0
.target sm_80
.address_size 64

	// .globl	average

.visible .func  (.param .b64 func_retval0) average(
	.param .b64 average_param_0,
	.param .b64 average_param_1
)
{
	.reg .f64 	%fd<5>;

	ld.param.f64 	%fd1, [average_param_0];
	ld.param.f64 	%fd2, [average_param_1];
	add.rn.f64 	%fd3, %fd1, %fd2;
	mul.rn.f64 	%fd4, %fd3, 0d3FE0000000000000;
	st.param.f64 	[func_retval0], %fd4;
	ret;

}
```

逐行看：

- `.target sm_80`：目标是计算能力 8.0 的 GPU。
- `.func average(...)`：一个 GPU 上的**设备函数**，参数和返回值都是 64 位。
- `.reg .f64 %fd<5>`：声明 5 个 64 位浮点寄存器。
- `add.rn.f64`、`mul.rn.f64`：双精度加法和乘法，`.rn` 表示舍入到最近（round to nearest）。
- `0d3FE0000000000000`：就是 0.5，用十六进制写出的 double。
- **alloca 和 load/store 都没有了**：虽然 IR 里还有，但后端生成机器码时把它们优化掉了，变量都在寄存器里。

**前端（lexer、parser、codegen）一行没改，同一份 IR 就变成了 GPU 代码。** 这就是「一份 IR、多个后端」。

不过这段 PTX 还不能直接在 GPU 上运行：它是一个 `.func`（只能被其他 GPU 函数调用），而不是一个 `.entry`（kernel，可以从 CPU 端 launch）。下一节说要怎么补上这一步。

## 小结与练习

第 8 章没有改语言，只改了「编译出来的东西去哪里」：从 JIT 内存换成目标文件。但它揭示了整个 LLVM 架构最重要的一点：**后端是可以替换的。**

### 一句话记住每个概念

- **target triple**：用「架构-厂商-系统」字符串描述目标平台。
- **Target / TargetMachine**：一个后端 / 后端加上具体配置（CPU 型号、指令集特性）。
- **DataLayout**：目标平台上类型的大小和对齐方式。
- **addPassesToEmitFile**：一句调用接上整个后端，输出目标文件或汇编。

### 对 payoff 脚本的启示：从「生成 PTX」到「在 GPU 上跑」还差什么

上一节生成的是一个 GPU 设备函数。要把它变成能从 CPU 端 launch、每个线程算一条路径的 kernel，前端还要生成一个「外壳」函数。本文件夹的 `payoff_kernel.ll` 是一个最小的例子：

```llvm
target triple = "nvptx64-nvidia-cuda"

; payoff 本身：普通函数，就是前端从脚本生成的部分。这里用 max(S - 100, 0) 举例
define double @payoff(double %s) {
  %d = fsub double %s, 100.0
  %m = call double @llvm.maxnum.f64(double %d, double 0.0)   ; 用 intrinsic 而不是自己写分支
  ret double %m
}

; kernel 外壳：ptx_kernel 调用约定让它变成 .entry
define ptx_kernel void @payoff_kernel(ptr addrspace(1) %paths, ptr addrspace(1) %out, i32 %n) {
entry:
  ; 算出「我是第几个线程」：i = blockIdx.x * blockDim.x + threadIdx.x
  %tid = call i32 @llvm.nvvm.read.ptx.sreg.tid.x()
  %bid = call i32 @llvm.nvvm.read.ptx.sreg.ctaid.x()
  %bdim = call i32 @llvm.nvvm.read.ptx.sreg.ntid.x()
  %t = mul i32 %bid, %bdim
  %i = add i32 %t, %tid
  %ok = icmp slt i32 %i, %n             ; 越界检查
  br i1 %ok, label %body, label %done
body:
  %p = getelementptr double, ptr addrspace(1) %paths, i32 %i   ; 读第 i 条路径
  %s = load double, ptr addrspace(1) %p
  %v = call double @payoff(double %s)
  %q = getelementptr double, ptr addrspace(1) %out, i32 %i     ; 写第 i 个结果
  store double %v, ptr addrspace(1) %q
  br label %done
done:
  ret void
}
```

用 LLVM 20 的 `llc -mcpu=sm_80` 编译，生成的 PTX 里关键的几行是：

```
.visible .func  (.param .b64 func_retval0) payoff(     ← payoff 是设备函数
	max.f64 	%fd3, %fd2, 0d0000000000000000;         ← llvm.maxnum 变成了一条 GPU 指令，没有分支
.visible .entry payoff_kernel(                         ← kernel 是 .entry，可以从 CPU launch
	mov.u32 	%r1, %tid.x;                            ← 线程编号
	ld.global.f64 	%fd1, [%rd1];                    ← 从显存读路径数据
	st.global.f64 	[%rd2], %fd2;                    ← 写回结果
```

从 Kaleidoscope 的水平到你们的目标，前端还要做这几件事：

| 要做的事 | 在 IR 里怎么体现 |
| --- | --- |
| 生成 kernel 入口 | 用 `ptx_kernel` 调用约定、返回 `void` 的函数 |
| 算线程编号 | 调用 `llvm.nvvm.read.ptx.sreg.*` 这组 intrinsic |
| 读写显存 | 指针参数用 `addrspace(1)`（全局内存），结果通过指针写回去 |
| 数学函数 | 用 `llvm.maxnum`、`llvm.exp` 等 intrinsic，或链接 NVIDIA 的 libdevice |
| 加载和执行 | 把 PTX 文本交给 CUDA 驱动：`cuModuleLoadData` → `cuModuleGetFunction` → `cuLaunchKernel` |

最后一步不属于 LLVM，是 CUDA Driver API 的工作，要在有 NVIDIA 显卡的机器上进行（Mac 上可以生成 PTX，但跑不了）。

### 动手练习

- [ ] 在 Mac 上编译运行第 8 章代码，生成 `output.o`，用 `main.cpp` 链接调用。
- [ ] 运行 `$(brew --prefix llvm)/bin/llvm-config --targets-built`，确认你的 LLVM 里有 NVPTX。
- [ ] 照上一节改四行，在 Mac 上生成 `output.ptx`。再输入一个带 if 的函数（第 5 章的语法第 8 章也支持），看 PTX 里的分支长什么样。
- [ ] 用 `$(brew --prefix llvm)/bin/llc -mcpu=sm_80 payoff_kernel.ll -o payoff_kernel.ptx` 编译本文件夹里的示例，对照着读生成的 PTX。如果有可用的 NVIDIA GPU 机器，可以用 PyCUDA 几行代码加载并运行它。
