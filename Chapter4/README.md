# LLVM Kaleidoscope 教程精读 · 第 4 章：加入 JIT 和优化器

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 4 章标签页（2026-12-05）。运行结果来自本文件夹的 `toy.cpp`，在 LLVM 20 上编译（JIT 头文件做了两处 API 适配，`toy.cpp` 未改动）。

## 第 4 章概览：让 IR 先变好，再真正跑起来

第 4 章给 Kaleidoscope 加了两样东西：**优化器**，把 codegen 生成的「笨」IR 改写得更高效；**JIT**，把 IR 当场编译成机器码并执行。做完这一章，输入 `4+5;` 终于会打印 `Evaluated to 9.000000`。

对照编译器的三段，这一章补上的正是中端和后端：

| 阶段 | 第 3 章 | 第 4 章 |
| --- | --- | --- |
| 前端（AST → IR） | 有 | 有，几乎没变 |
| 中端（优化 IR） | 只有 IRBuilder 顺手做的常量折叠 | 加入 4 个优化 pass |
| 后端（IR → 机器码） | 无，只打印 IR | 用 ORC JIT 编译成本机机器码并执行 |

本章代码以本机 `Chapter4/toy.cpp` 和 `include/KaleidoscopeJIT.h` 为准，讲解参考 [官方第 4 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl04.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

**关于版本**：本机这份代码用的是比较新的 LLVM API（`KaleidoscopeJIT.h` 引用了 `SelfExecutorProcessControl.h`，这个头文件在 LLVM 20 里还没有）。本章的运行结果是在 LLVM 20 上、给 JIT 头文件改了两处小的 API 差异后跑出来的。`toy.cpp` 一行没改，输出的 IR 和计算结果应该一致。

**对 payoff 脚本的启示**：这一章 Kaleidoscope 的目标是「在本机 CPU 上 JIT」。你们的目标是 GPU，后端会换成「生成 PTX，交给 CUDA 驱动加载」。但中间的优化 pass 部分可以原样照搬：同一套 pass 对 CPU 和 GPU 的 IR 都适用。

## 4.2–4.3 优化 pass：常量折叠不够用，交给 LLVM 的 pass

### 常量折叠的局限

第 3 章里 IRBuilder 会顺手折叠常量，`1+2+x` 会直接变成 `3+x`。但它只看得到「当前这一条指令」，稍微绕一点就不行了。官方教程用的例子是：

```
def test(x) (1+2+x)*(x+(1+2));
```

两个括号算的都是 x+3。用第 3 章的代码（没有优化器）实际跑出来是：

```llvm
define double @test(double %x) {
entry:
  %addtmp = fadd double 3.000000e+00, %x       ; 3 + x
  %addtmp1 = fadd double %x, 3.000000e+00      ; x + 3，又算了一遍
  %multmp = fmul double %addtmp, %addtmp1
  ret double %multmp
}
```

常量部分已经折叠了（1+2 变成了 3），但 `3+x` 和 `x+3` 被当成两个不同的计算。想发现它们是同一个值，需要先把操作数换成统一的顺序（重新结合），再消除重复计算（公共子表达式消除）。这些就是优化 pass 的工作。

加上本章的优化器后，同一个函数变成：

```llvm
define double @test(double %x) {
entry:
  %addtmp = fadd double %x, 3.000000e+00       ; 只算一次 x+3
  %multmp = fmul double %addtmp, %addtmp       ; 自己乘自己
  ret double %multmp
}
```

### 四个 pass 各做什么

**pass** 是 LLVM 里「对 IR 做一种特定变换」的模块。优化器就是把若干个 pass 排成一个流水线，依次对 IR 动手。本章用了 4 个：

| pass | 作用 | 在上面例子里做了什么 |
| --- | --- | --- |
| `InstCombinePass` | 窗口式的小优化：把几条指令合并成更简单的形式，比如 `x*1` → `x` | 把常量统一放到右边：`3+x` → `x+3` |
| `ReassociatePass` | 重新结合：调整加法、乘法的操作数顺序，让更多东西能被合并 | 把表达式整理成统一形式 |
| `GVNPass` | 全局值编号（Global Value Numbering）：发现算的是同一个值的重复指令，只留一个 | 两个 `x+3` 合并成一个 |
| `SimplifyCFGPass` | 简化控制流图：删掉走不到的基本块、合并可以合并的块 | 本例只有一个块，没有事做；第 5 章有了 if/for 才有用 |

### 搭建优化流水线

代码用的是 LLVM 的「新 pass manager」，需要的对象比较多，全部在 `InitializeModuleAndManagers()` 里创建：

```cpp
static std::unique_ptr<FunctionPassManager> TheFPM;       // 装「变换」pass 的流水线
static std::unique_ptr<LoopAnalysisManager> TheLAM;       // 四个「分析管理器」，分别管循环、函数、
static std::unique_ptr<FunctionAnalysisManager> TheFAM;   // 调用图强连通分量、模块四个层级的分析结果
static std::unique_ptr<CGSCCAnalysisManager> TheCGAM;
static std::unique_ptr<ModuleAnalysisManager> TheMAM;
static std::unique_ptr<PassInstrumentationCallbacks> ThePIC;   // 在 pass 之间插入自定义行为的钩子
static std::unique_ptr<StandardInstrumentations> TheSI;        // 标准的钩子实现（打印日志等）

static void InitializeModuleAndManagers() {
  ...
  // 创建流水线和分析管理器
  TheFPM = std::make_unique<FunctionPassManager>();
  TheLAM = std::make_unique<LoopAnalysisManager>();
  TheFAM = std::make_unique<FunctionAnalysisManager>();
  TheCGAM = std::make_unique<CGSCCAnalysisManager>();
  TheMAM = std::make_unique<ModuleAnalysisManager>();
  ThePIC = std::make_unique<PassInstrumentationCallbacks>();
  TheSI = std::make_unique<StandardInstrumentations>(*TheContext, /*DebugLogging*/ true);
  TheSI->registerCallbacks(*ThePIC, TheMAM.get());

  // 按顺序往流水线里放入 4 个变换 pass
  TheFPM->addPass(InstCombinePass());
  TheFPM->addPass(ReassociatePass());
  TheFPM->addPass(GVNPass());
  TheFPM->addPass(SimplifyCFGPass());

  // 变换 pass 需要用到各种分析结果（比如 GVN 要知道支配关系），
  // PassBuilder 把标准的分析登记到各个管理器里，并把它们互相关联起来
  PassBuilder PB;
  PB.registerModuleAnalyses(*TheMAM);
  PB.registerFunctionAnalyses(*TheFAM);
  PB.crossRegisterProxies(*TheLAM, *TheFAM, *TheCGAM, *TheMAM);
}
```

然后在 `FunctionAST::codegen` 里，函数生成并验证通过后，多加一行：

```cpp
    verifyFunction(*TheFunction);
    TheFPM->run(*TheFunction, *TheFAM);   // 新增：就地优化这个函数
    return TheFunction;
```

### 要点和扩展

- **变换 pass 和分析 pass**：变换 pass 会改写 IR（上面那 4 个）；分析 pass 只计算信息、不改 IR，比如「哪个基本块支配哪个」。分析结果由分析管理器缓存，IR 被改动后会自动失效重算。这就是为什么要搭这么多管理器。
- **函数级 pass**：本章只用了函数级的流水线，每输入一个函数就优化一个。真实编译器还会跑模块级的 pass，比如函数内联（把小函数的函数体直接展开到调用处）。
- **顺序很重要**：同样的 pass，换个顺序效果可能不同。例子里先 InstCombine 和 Reassociate 把形式整理统一，GVN 才认得出两个 `x+3` 是同一个值。正式的优化级别（`-O2`、`-O3`）就是 LLVM 精心调好的几十个 pass 的组合。
- **浮点重新结合的边界**：上面 `3+x` → `x+3` 只是交换律，对浮点数是精确成立的。但像 `(a+b)+c` → `a+(b+c)` 这种结合律，对浮点数不成立（舍入误差不同），没有 fast-math 标志时 Reassociate 不会做。

**对 payoff 脚本的启示**：你们不必自己写任何优化。只要 codegen 生成正确的 IR，哪怕很啰嗦（比如同一个路径观测值反复读取、同一个子表达式写了多次），LLVM 的 pass 都会帮你清理干净。这正是编译版本比解释器快的重要原因之一。但要注意 CPU/GPU 对账问题：启用哪些浮点优化，要在两边保持一致。

## 4.4 加入 JIT：编译、找到入口、当成普通函数调用

JIT 的流程可以概括成四步：把 Module 交给 JIT 编译 → 按名字查到函数的机器码地址 → 把地址当成 C++ 函数指针 → 调用它。

### KaleidoscopeJIT：教程给的一个小封装

LLVM 的 JIT 框架叫 **ORC**（On-Request Compilation），功能很强但接口复杂。教程在 `include/KaleidoscopeJIT.h` 里把它包成了一个只有几个方法的小类，第 4 章只需要用到这些：

```cpp
class KaleidoscopeJIT {
  ...
public:
  static Expected<std::unique_ptr<KaleidoscopeJIT>> Create();   // 创建一个针对本机的 JIT

  const DataLayout &getDataLayout() const;                       // 本机的数据布局（类型大小、对齐等）
  JITDylib &getMainJITDylib();                                   // JIT 里放代码的「虚拟动态库」

  // 把一个模块交给 JIT。RT 可选，用来追踪这个模块占用的内存，以便之后单独释放
  Error addModule(ThreadSafeModule TSM, ResourceTrackerSP RT = nullptr);

  // 按名字查找一个符号（函数），返回它的地址
  Expected<ExecutorSymbolDef> lookup(StringRef Name);
};
```

`main()` 里先初始化本机后端，再创建 JIT：

```cpp
int main() {
  InitializeNativeTarget();             // 启用本机架构的后端（Mac 上是 AArch64）
  InitializeNativeTargetAsmPrinter();   // 生成机器码要用到
  InitializeNativeTargetAsmParser();
  ...
  TheJIT = ExitOnErr(KaleidoscopeJIT::Create());
  InitializeModuleAndManagers();
  MainLoop();
}
```

`ExitOnErr` 是 LLVM 的一个小工具：ORC 的函数大多返回 `Expected<T>` 或 `Error`（可能成功、也可能带着错误），`ExitOnErr(...)` 的意思是「成功就取出结果，失败就打印错误并退出程序」。

创建每个新模块时，还要设置和 JIT 一致的数据布局：

```cpp
TheModule->setDataLayout(TheJIT->getDataLayout());
```

### 执行顶层表达式

这是本章最关键的一段。输入 `4+5;` 时：

```cpp
static void HandleTopLevelExpression() {
  if (auto FnAST = ParseTopLevelExpr()) {
    if (FnAST->codegen()) {          // ① 生成 __anon_expr 函数的 IR（并优化）

      // ② 建一个 ResourceTracker，专门追踪这个匿名表达式的内存，用完就能单独释放
      auto RT = TheJIT->getMainJITDylib().createResourceTracker();

      // ③ 把当前 Module 和它的 Context 打包，整个交给 JIT
      auto TSM = ThreadSafeModule(std::move(TheModule), std::move(TheContext));
      ExitOnErr(TheJIT->addModule(std::move(TSM), RT));
      InitializeModuleAndManagers();   // 旧的交出去了，建一套新的给下一条输入用

      // ④ 按名字在 JIT 里查找 __anon_expr。这一步会触发真正的编译
      auto ExprSymbol = ExitOnErr(TheJIT->lookup("__anon_expr"));

      // ⑤ 把地址转成「无参数、返回 double」的函数指针，当成普通 C++ 函数调用
      double (*FP)() = ExprSymbol.toPtr<double (*)()>();
      fprintf(stderr, "Evaluated to %f\n", FP());

      // ⑥ 算完了，把这个匿名模块从 JIT 里删掉，释放它的内存
      ExitOnErr(RT->remove());
    }
  } else {
    getNextToken();
  }
}
```

### 要点和扩展

- **`double (*FP)()` 是什么写法**：C/C++ 的函数指针。意思是「`FP` 是一个指针，指向一个不接受参数、返回 double 的函数」。JIT 编译出的机器码就放在内存里某个地址上，把这个地址转成函数指针，`FP()` 就是直接跳过去执行，和调用一个普通的 C++ 函数完全一样。这也就是「JIT 之后跑的就是现成的机器码」。
- **第 ③ 步就是「把所有权交给 JIT」**：`std::move(TheModule)` 和 `std::move(TheContext)` 之后，两个全局变量都变成空指针，所以紧接着要用 `InitializeModuleAndManagers()` 重新建一套。这也解释了为什么它们必须是 `unique_ptr`。
- **真正的编译发生在 `lookup` 时**：`addModule` 只是登记，ORC 会等到有人查找这个符号时才编译，这就是「On-Request」的意思。
- **ResourceTracker**：追踪一组代码占用的资源。匿名表达式算完就没用了，`RT->remove()` 把它的机器码和内存都释放掉；下一个顶层表达式又叫 `__anon_expr`，也不会重名冲突。函数定义则不传 RT（用默认的），一直留在 JIT 里供以后调用。

**对 payoff 脚本的启示**：GPU 路线的流程和这里几乎一一对应：生成 IR → 交给后端编译（NVPTX 后端生成 PTX，再由 CUDA 驱动加载）→ 按名字拿到 kernel（`cuModuleGetFunction`）→ 反复 launch。ResourceTracker 对应的是编译缓存：哪些编译结果要长期保留，哪些用完就释放。开发阶段也可以先用这套 CPU JIT 跑 payoff，和解释器对账，确认 codegen 正确后再换成 GPU 后端。

## 4.5 每个函数一个模块：用 FunctionProtos 记住所有原型

### 为什么要拆成多个模块

上一节里，顶层表达式算完就用 `RT->remove()` 删掉。但 ResourceTracker 管的是**整个模块**：如果一个函数定义和一个顶层表达式在同一个模块里，删掉表达式时会把那个函数也一起删掉，之后再调用它就会报「找不到符号」。

教程的解决办法是：**每个函数定义、每个顶层表达式，都放进自己独立的模块**。这样删表达式就只删它自己。所以 `HandleDefinition` 也改成了生成完就把模块交给 JIT：

```cpp
static void HandleDefinition() {
  if (auto FnAST = ParseDefinition()) {
    if (auto *FnIR = FnAST->codegen()) {
      ...                                    // 打印 IR
      ExitOnErr(TheJIT->addModule(            // 这个函数所在的模块整个交给 JIT（不传 RT，永久保留）
          ThreadSafeModule(std::move(TheModule), std::move(TheContext))));
      InitializeModuleAndManagers();          // 下一个定义用新模块
    }
  } else {
    getNextToken();
  }
}
```

### 新问题：新模块里看不到以前的函数

拆开之后又引出一个问题。假设先 `def testfunc(x y) ...`，再输入 `testfunc(4, 10);`：第二句在一个**全新的模块**里生成，`TheModule->getFunction("testfunc")` 找不到它，因为它在另一个模块里。

解决办法：用一个全局的 map 记住**所有见过的函数原型**，当前模块里没有时，就用原型在当前模块里**重新造一个声明**。真正的函数体在别的模块里，由 JIT 在链接时按名字找到它。

```cpp
static std::map<std::string, std::unique_ptr<PrototypeAST>> FunctionProtos;   // 函数名 → 最新的原型

Function *getFunction(std::string Name) {
  // ① 先看当前模块里有没有
  if (auto *F = TheModule->getFunction(Name))
    return F;

  // ② 没有的话，用记下的原型在当前模块里造一个声明
  auto FI = FunctionProtos.find(Name);         // 注意用的是 find，不是 []，不会插入空条目
  if (FI != FunctionProtos.end())
    return FI->second->codegen();              // FI->second 就是 map 里存的 PrototypeAST

  // ③ 连原型都没有：确实不存在
  return nullptr;
}
```

然后把原来直接调 `TheModule->getFunction` 的地方，都换成这个新的 `getFunction`。`CallExprAST::codegen` 里变成：

```cpp
Function *CalleeF = getFunction(Callee);
```

`FunctionAST::codegen` 的开头也变了：

```cpp
Function *FunctionAST::codegen() {
  // 把原型的所有权交给 FunctionProtos，但先用一个引用 P 记住它，后面还要用
  auto &P = *Proto;
  FunctionProtos[Proto->getName()] = std::move(Proto);
  Function *TheFunction = getFunction(P.getName());
  if (!TheFunction)
    return nullptr;
  ...   // 后面和第 3 章一样，只是多了 TheFPM->run(...)
}
```

`HandleExtern` 也会把 extern 的原型存进 `FunctionProtos`，这样以后任何模块里都能调用它。

### 要点和扩展

- **`auto &P = *Proto;` 为什么要这样写**：下一行 `std::move(Proto)` 之后，成员 `Proto` 就变成空指针了。但原型对象本身没有被销毁，只是换了主人，现在归 `FunctionProtos` 所有。`P` 是对这个对象的引用，也就是「借用」，所以 move 之后依然可以通过 `P` 访问它。
- **不能重新定义同名函数**：官方教程提到，早期版本中「最新的定义优先」，可以重新 `def` 同名函数；但从 LLVM 9 起，JIT 里不允许同名符号重复定义。用本机代码实际试了：第二次 `def foo(x) x*2;` 会报 `Duplicate definition of symbol 'foo'`。
- **第 3 章的 extern bug 仍然存在**：`HandleExtern` 不会把模块交给 JIT，extern 造的声明会留在当前模块里。紧接着 `def foo2(b)` 时，`getFunction` 的第 ① 步就在当前模块里找到了参数名为 `a` 的旧声明，和第 3 章一样报 "Unknown variable name"。实际跑 `extern foo2(a); def foo2(b) b; foo2(7);`，最后一句直接报 `JIT session error: Symbols not found: [ foo2 ]`，并且由于 `ExitOnErr`，整个程序直接退出了。第 3 章做的修复可以搬到这里再用一次。

**对 payoff 脚本的启示**：「原型表 + 每个模块里重新声明」这个模式，对应你们将来的「库函数」管理：比如一组公用的辅助函数（随机数、插值、曲线查询）只编译一次，每个 payoff 脚本的模块里只放它们的声明，链接时再接上。另外，生产系统里不要用 `ExitOnErr` 这种「一出错就退出进程」的工具：一个脚本编译失败，不应该把整个定价服务带崩。

## 调用外部函数：JIT 怎么找到 sin 和 putchard

`extern sin(x);` 只是在 IR 里声明了一个叫 `sin` 的函数，并没有函数体。调用它时，JIT 必须在某个地方找到叫 `sin` 的机器码。它的查找顺序是：

1. **先在 JIT 自己的模块里找**：之前 `def` 过的函数都在这里。
2. **找不到就在当前进程的符号里找**：也就是 `toy` 这个程序自己，以及它链接的所有动态库（比如数学库 libm）。

第 2 步是在 `KaleidoscopeJIT` 的构造函数里设置的：

```cpp
MainJD.addGenerator(
    cantFail(DynamicLibrarySearchGenerator::GetForCurrentProcess(DL.getGlobalPrefix())));
// 「在 JIT 里找不到的符号，去当前进程里找」，底层就是 dlsym
```

所以 `sin`、`cos` 能直接调：`toy` 程序链接了 C 数学库，JIT 在进程里就能找到它们。

### 自己写的库函数：putchard 和 printd

利用同样的机制，可以在 `toy.cpp` 里用 C++ 写几个函数，让 Kaleidoscope 代码调用。代码末尾有两个：

```cpp
#ifdef _WIN32
#define DLLEXPORT __declspec(dllexport)   // Windows 上要显式导出符号
#else
#define DLLEXPORT                          // 其他平台不需要
#endif

/// putchard：参数是 double 的 putchar，打印一个字符，返回 0
extern "C" DLLEXPORT double putchard(double X) {
  fputc((char)X, stderr);
  return 0;
}

/// printd：按 "%f\n" 格式打印一个 double，返回 0
extern "C" DLLEXPORT double printd(double X) {
  fprintf(stderr, "%f\n", X);
  return 0;
}
```

在 Kaleidoscope 里声明后就能调用：

```
extern putchard(x);
putchard(120);       ← 打印字符 'x'（ASCII 120）
```

### 要点和扩展

- **`extern "C"` 的作用**：C++ 编译器会把函数名「改编」（name mangling），把参数类型信息编进符号名，`putchard(double)` 在符号表里可能变成 `_Z8putchardd` 这样的名字。JIT 按 `putchard` 去找就找不到了。`extern "C"` 告诉编译器按 C 语言的规则命名，符号名就是 `putchard`。
- **参数和返回值都是 double**：因为 Kaleidoscope 只有 double，外部函数的签名必须和 IR 里的声明一致，否则调用时参数会传错。这是「调用约定」的实际含义：IR 里的声明和 C 函数的签名对得上，机器码才能正确地传参。
- **链接时要导出符号**：官方教程提到，Linux 上编译时需要加 `-rdynamic`，把可执行文件里的符号放进动态符号表，否则运行时找不到 `putchard`。Mac 上见下一节。
- **为什么 `foo` 里的两次 `sin(x)` 没有被合并**：在下一节的运行结果里会看到，`sin(x)*sin(x)` 生成了两次 `call @sin`，GVN 没有把它们合并。原因是优化器只看到一行 `declare double @sin(double)`，不知道这个函数有没有副作用（比如它也可能像 `putchard` 一样打印东西），所以不敢只调一次。如果在声明上标注「无副作用」的属性，或者运行能识别 C 标准库函数的模块级 pass，就能合并。

**对 payoff 脚本的启示**：payoff 里大量用到 `exp`、`log`、`max`、`min`，如果优化器不知道它们没有副作用，重复调用就不会被消除。生成声明时给这些数学函数加上「只读/无副作用」的属性，或者直接用 LLVM 内置的数学 intrinsic（比如 `llvm.exp.f64`、`llvm.maxnum.f64`），优化器就能放心优化。intrinsic 还有一个好处：NVPTX 后端会把它们直接映射到 GPU 的数学指令或 libdevice，前端不用关心 CPU 和 GPU 各自链接什么库。

## 实际运行结果

下面是用 `Chapter4/toy.cpp` 实际编译运行的输出（LLVM 20），去掉了提示符。

**1. 顶层表达式终于会计算了：`4+5;`**

```
Evaluated to 9.000000
```

和第 3 章不同，这里不再打印 `__anon_expr` 的 IR，而是直接编译、执行、打印结果。

**2. 优化器的效果：`def test(x) (1+2+x)*(x+(1+2));` 然后 `test(2);`**

```llvm
define double @test(double %x) {
entry:
  %addtmp = fadd double %x, 3.000000e+00
  %multmp = fmul double %addtmp, %addtmp
  ret double %multmp
}
```

```
Evaluated to 25.000000
```

两个 `x+3` 被合并成一个，(2+3)² = 25。

**3. 调用 C 数学库：`extern sin(x); extern cos(x); sin(1.0);`**

```
Read extern: declare double @sin(double)
Read extern: declare double @cos(double)
Evaluated to 0.841471
```

**4. 在自己的函数里调用库函数：`def foo(x) sin(x)*sin(x) + cos(x)*cos(x);` 然后 `foo(4.0);`**

```llvm
define double @foo(double %x) {
entry:
  %calltmp = call double @sin(double %x)
  %calltmp1 = call double @sin(double %x)      ; 第二次调 sin，没有被合并
  %multmp = fmul double %calltmp, %calltmp1
  %calltmp2 = call double @cos(double %x)
  %calltmp3 = call double @cos(double %x)
  %multmp4 = fmul double %calltmp2, %calltmp3
  %addtmp = fadd double %multmp, %multmp4
  ret double %addtmp
}
```

```
Evaluated to 1.000000
```

sin² + cos² = 1，结果正确。注意重复的 `call @sin` 和 `call @cos` 都还在，原因见上一节。

**5. 调用自己写的库函数：`extern putchard(x); putchard(120);`**

```
xEvaluated to 0.000000
```

`x` 是 putchard 打印的字符（它不换行），紧接着是驱动程序打印的返回值 0。

**6. 函数定义后可以反复调用：`def testfunc(x y) x + y*2;`**

```
testfunc(4, 10);  →  Evaluated to 24.000000
testfunc(5, 10);  →  Evaluated to 25.000000
```

每个顶层表达式都在自己的模块里，算完就删；`testfunc` 在另一个模块里一直保留，所以可以调用任意多次。这就是 4.5 节拆分模块的意义。

**7. 出错的情况**

| 输入 | 输出 | 说明 |
| --- | --- | --- |
| `def foo(x) x;` 后再 `def foo(x) x*2;` | `Duplicate definition of symbol 'foo'` | LLVM 9 起不允许重复定义 |
| `extern foo2(a); def foo2(b) b; foo2(7);` | `Unknown variable name`，然后 `JIT session error: Symbols not found: [ foo2 ]` | 第 3 章的 bug 还在；最后一步 `ExitOnErr` 让程序直接退出 |

第二行里，`foo2(7)` 生成时能从 `FunctionProtos` 里拿到原型，造出声明，IR 层面一切正常；但到了 JIT 链接时，哪里都找不到叫 `foo2` 的机器码，这才报错。这是「声明和定义分离」以后新出现的一类错误：编译期不报，链接期才报。

## 在 Mac 上编译运行

和第 3 章相比，只有两处变化：`--libs` 后面多了 JIT 和本机后端的组件，以及加上 `-rdynamic` 导出符号。在 `Chapter4` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs core orcjit native) \
  -rdynamic -o toy
./toy
```

| 参数 | 作用 |
| --- | --- |
| `core` | IR 相关的类，第 3 章就有 |
| `orcjit` | ORC JIT 框架 |
| `native` | 本机架构的后端（Mac 上是 AArch64），对应代码里的 `InitializeNativeTarget()` |
| `-rdynamic` | 把可执行文件自己的符号导出到动态符号表，让 JIT 能找到 `putchard`、`printd` |

几个注意点：

- **必须在 `Chapter4` 文件夹里编译**：`toy.cpp` 第一行是 `#include "../include/KaleidoscopeJIT.h"`，靠相对路径找到上一级的 `include` 文件夹。
- **链接会比第 3 章慢不少**：JIT 和后端要链接的库多得多，生成的可执行文件也大很多。
- **如果调用 `putchard` 时报 `Symbols not found: [ putchard ]`**：说明符号没有导出，检查是不是漏了 `-rdynamic`。
- **用 VS Code 调试**：第 3 章的 `tasks.json` 把 `Chapter3` 换成 `Chapter4`、`--libs core` 换成 `--libs core orcjit native`、末尾加上 `-rdynamic` 就能用。

试验用的输入：

```bash
printf 'def test(x) (1+2+x)*(x+(1+2));\ntest(2);\nextern sin(x);\nsin(1.0);\nextern putchard(x);\nputchard(120);\n' | ./toy
```

## 小结与练习

第 4 章做完，Kaleidoscope 已经是一个能交互式地定义函数、调用 C 库、当场算出结果的小语言了。剩下最大的缺口是控制流：还没有 if 和循环，这是第 5 章的内容。

### 一句话记住每个概念

- **pass**：对 IR 做一种变换的模块；优化器 = 若干个 pass 排成的流水线。
- **InstCombine / Reassociate / GVN / SimplifyCFG**：小优化、重排操作数、消除重复计算、简化控制流。
- **JIT**：把 Module 交给 JIT → `lookup` 拿到地址 → 转成函数指针 → 调用。
- **ResourceTracker**：追踪一个模块的内存，用完可以单独释放。
- **FunctionProtos**：记住所有原型，让每个新模块都能重新声明以前的函数。
- **符号解析**：先在 JIT 的模块里找，再在当前进程里找；`extern "C"` 让 C++ 函数能被按名字找到。

### 常见疑问

- **优化在哪一步发生**：在 `FunctionAST::codegen` 里，`verifyFunction` 之后、交给 JIT 之前。打印出来的 IR 已经是优化后的。
- **为什么每个模块都要重建一套 pass manager**：pass manager 和分析管理器缓存的分析结果属于具体的 Context 和模块。旧的 Context 交给了 JIT，配套的管理器也得跟着重建。
- **`Expected<T>` 是什么**：LLVM 的错误处理类型，要么装着一个 T，要么装着一个错误。和 Rust 的 `Result`、C++23 的 `std::expected` 是同一个思路。LLVM 不用 C++ 异常，所以错误都这样传递。

### 对 payoff 脚本的启示

这一章提供了一个很实用的开发策略：**先用 CPU JIT 跑通，再换 GPU 后端。** 写好 payoff 脚本的 codegen 后，可以先照这一章的方式在 CPU 上 JIT 执行，和现有的解释器逐条路径对账。CPU 上调试方便，可以直接用调试器和打印。确认 IR 正确之后，再把后端换成 NVPTX，这时如果结果不对，问题就能锁定在 GPU 相关的部分（内存布局、线程索引、数学库、浮点设置），而不是 codegen 本身。

### 动手练习

- [ ] 编译运行第 4 章代码，把「实际运行结果」里的输入试一遍。
- [ ] 把 `InitializeModuleAndManagers` 里的四个 `addPass` 全部注释掉，再输入 `def test(x) (1+2+x)*(x+(1+2));`，对比优化前后的 IR。再试着只留 GVN，看它自己能不能合并两个 `x+3`。
- [ ] 在 `toy.cpp` 里仿照 `printd` 再写一个库函数，比如 `extern "C" double square(double x)`，在 Kaleidoscope 里 `extern` 并调用它。再去掉 `extern "C"` 试一次，看报什么错。
- [ ] 把第 3 章对 extern bug 的修复搬到第 4 章。提示：这里的情况变了，函数定义会先把新原型存进 `FunctionProtos`，想一想问题出在 `getFunction` 的哪一步。
- [ ] 把 `HandleTopLevelExpression` 里的 `ExitOnErr(TheJIT->lookup(...))` 改成在出错时打印错误、但不退出程序。提示：用 `if (auto Sym = TheJIT->lookup(...))` 判断成败，失败时用 `Sym.takeError()` 取出错误。
