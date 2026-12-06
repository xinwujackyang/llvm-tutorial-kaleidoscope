# LLVM Kaleidoscope 教程精读 · 第 3 章：从 AST 生成 LLVM IR

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 3 章标签页（2026-12-05）。文中 IR 输出均为本文件夹 `toy.cpp` 用 LLVM 18 实际编译运行的结果。

## 第 3 章概览：给每个 AST 节点写一个 codegen()

第 3 章把第 2 章得到的 AST 翻译成 LLVM IR。做法是给每个 AST 类加一个 `codegen()` 成员函数，它递归地遍历树，每到一个节点就生成对应的 IR 指令。做完这一章，程序还不能执行代码，但会把每个函数的 IR 打印出来；真正运行要等第 4 章的 JIT。

这一章的代码量比第 2 章少得多，因为最难的部分（指令选择、寄存器分配、机器码生成）都由 LLVM 完成，前端只需要把树翻译成 IR。这正是你们 payoff 脚本项目要走的路：你们只写「脚本 → IR」这一段。

本章代码以你本机 `Chapter3/toy.cpp` 为准（和你装的 LLVM 版本对应），讲解参考 [官方第 3 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl03.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

### 先认识 LLVM IR

LLVM IR 是一种「与具体硬件无关的汇编」。看一个例子，输入：

```
def foo(x y) x+y*2;
```

本章生成的 IR 是这样的（每行的含义写在右边）：

```llvm
define double @foo(double %x, double %y) {   ; 定义函数 foo：两个 double 参数，返回 double
entry:                                        ; 基本块（basic block）的标签
  %multmp = fmul double %y, 2.000000e+00      ; 浮点乘：y * 2
  %addtmp = fadd double %x, %multmp           ; 浮点加：x + 上一步的结果
  ret double %addtmp                          ; 返回
}
```

对照 AST 看：`BinaryExprAST('+', x, BinaryExprAST('*', y, 2))`。codegen 先递归生成子树（`y*2` → `%multmp`），再生成父节点（`x + %multmp` → `%addtmp`）。**树越靠下的节点，指令越靠前**，和第 2 章「越靠下越先计算」是一回事。

几个要点：

- **`@` 开头是全局名字**（函数），**`%` 开头是局部值**（参数、指令结果）。
- **有类型**：每条指令都写明类型，这里全是 `double`。Kaleidoscope 只有 double，所以 IR 里也只有 double。
- **SSA（静态单赋值）**：每个 `%` 值只被赋值一次，之后不再改变。`%multmp` 一旦算出来就是常量。IR 里没有「变量被修改」这回事，这让优化器很容易分析数据流。可变变量怎么办？第 7 章讲。
- **基本块**：一串顺序执行的指令，最后一条必须是跳转或返回（`ret`）。本章每个函数只有一个基本块 `entry`，第 5 章加 if/for 后才会有多个。

**对 payoff 脚本的启示**：之前说的「同一份 IR，既能编译到 CPU，也能编译到 GPU」，指的就是这种 IR。上面这段 `@foo`，换一个后端就能变成 x86 指令或 NVPTX 指令，前端完全不用改。

## 3.2 准备工作：codegen() 和四个全局对象

这一节做两件事：给 AST 类加上 `codegen()` 声明，再准备好生成 IR 需要的四个全局对象。

### 给 AST 加 codegen()

```cpp
#include "llvm/IR/IRBuilder.h"     // 以及 Constants.h、Function.h、Module.h、Verifier.h 等
...
using namespace llvm;               // 之后可以直接写 Value、Function，不用写 llvm::Value

/// 所有表达式节点的基类
class ExprAST {
public:
  virtual ~ExprAST() = default;
  virtual Value *codegen() = 0;     // 纯虚函数：每个子类必须自己实现
};

class NumberExprAST : public ExprAST {
  double Val;
public:
  NumberExprAST(double Val) : Val(Val) {}
  Value *codegen() override;        // override：声明这是在重写基类的虚函数
};

// VariableExprAST、BinaryExprAST、CallExprAST 同样各加一行 Value *codegen() override;

class PrototypeAST {
  ...
  Function *codegen();              // 原型生成的是一个函数声明，所以返回 Function*
  const std::string &getName() const { return Name; }
};

class FunctionAST {
  ...
  Function *codegen();              // 函数定义也返回 Function*
};
```

- **`Value *` 是什么**：LLVM 里「一个值」的基类。常量、函数参数、每条指令的结果，都是 `Value`。在 SSA 形式下，一个 `Value` 就是一个只赋值一次的量，比如上一节的 `%multmp`。
- **`= 0`（纯虚函数）**：`ExprAST` 本身不知道怎么生成代码，只规定「每种表达式都必须会生成代码」。子类不实现就编译不过。
- **为什么用虚函数而不是 Visitor 模式**：官方教程说明，虚函数写起来最简单。真实编译器（包括 LLVM 自己的 Clang）常用 Visitor 模式，把 codegen 逻辑从 AST 类里分出去，这样同一棵树可以有多种遍历（打印、类型检查、codegen）而不用改 AST 类。你们的 payoff 脚本如果已有解释器，大概率已经是 Visitor 或类似的 `eval(node)` 结构，加 codegen 时可以照着它写。

### 四个全局对象

```cpp
static std::unique_ptr<LLVMContext> TheContext;   // LLVM 的「大管家」
static std::unique_ptr<Module> TheModule;         // 装所有函数的容器
static std::unique_ptr<IRBuilder<>> Builder;      // 往函数里写指令的工具
static std::map<std::string, Value *> NamedValues; // 符号表：变量名 → 它对应的 Value

/// codegen 出错时用：打印错误，返回空指针
Value *LogErrorV(const char *Str) {
  LogError(Str);
  return nullptr;
}

/// 在 main() 里调用，创建这三个对象
static void InitializeModule() {
  TheContext = std::make_unique<LLVMContext>();
  TheModule = std::make_unique<Module>("my cool jit", *TheContext);   // 模块名随便取
  Builder = std::make_unique<IRBuilder<>>(*TheContext);
}
```

| 对象 | 作用 | 类比 |
| --- | --- | --- |
| `LLVMContext` | 持有 LLVM 的核心数据：类型表、常量表等。全程只需要一个，创建其他对象时把它传进去 | 整个工地的总仓库 |
| `Module` | 顶层容器，装着所有函数和全局变量。生成的 IR 都归它所有 | 一个 .cpp 文件编译出的 .o |
| `IRBuilder` | 记住「下一条指令插到哪里」，并提供 `CreateFAdd`、`CreateCall` 等方法生成指令 | 拿着笔、停在某一行的人 |
| `NamedValues` | 当前作用域里，名字对应哪个 `Value`。本章只装函数参数 | 变量名到寄存器的对照表 |

### 要点和扩展

- **codegen() 返回的是裸指针**：`Value *`、`Function *` 都是裸指针，不是 `unique_ptr`。原因是所有权：生成的指令和函数**归 Module 所有**，Module 销毁时会一起释放。codegen 只是把它们「借」给调用者用。这正是之前讲的「一个容器统一拥有所有节点，节点之间用裸指针互相引用」的做法。
- **AST 和 IR 是两套对象**：AST 节点归 parser 产出的 `unique_ptr` 树所有；IR 对象归 Module 所有。codegen 读 AST，写 IR，两者的生命周期互不相干。所以 HandleDefinition 结束、AST 被释放后，生成的 IR 依然留在 Module 里。
- **`IRBuilder<>` 的尖括号**：IRBuilder 是模板类，尖括号里可以指定常量折叠器等定制参数；`<>` 表示全用默认值。默认的折叠器会在生成指令时顺手做常量折叠（3.5 节会看到效果）。

**对 payoff 脚本的启示**：`NamedValues` 是最需要按你们需求扩展的部分。payoff 脚本里的名字不止函数参数，还有路径观测值、合约参数、状态变量、事件日期等。设计时要想清楚每类名字在 IR 里对应什么：是入口函数的参数，是从某个数组里 load 出来的值，还是编译期就能确定的常量。

## 3.3 表达式 codegen：四种节点，四种翻译

四种表达式节点各有一个 `codegen()`，每个都只有几行：数字变成常量，变量查符号表，二元运算先生成两边再生成一条指令，函数调用先找到函数再生成 call 指令。

### 数字

```cpp
Value *NumberExprAST::codegen() {
  // APFloat：LLVM 的任意精度浮点数类型，这里用 double 值构造它
  // ConstantFP::get：拿到这个浮点常量对应的 Value
  return ConstantFP::get(*TheContext, APFloat(Val));
}
```

注意是 `get`，不是 `new`。LLVM 里常量是**唯一化（uniqued）**的：整个 Context 里值为 2.0 的 double 常量只有一个对象，谁要就把它给谁。所以常量不需要也不能自己 new。

### 变量

```cpp
Value *VariableExprAST::codegen() {
  // 在符号表里查这个名字
  Value *V = NamedValues[Name];
  if (!V)
    return LogErrorV("Unknown variable name");   // 没查到：用了未定义的变量
  return V;
}
```

变量本身不生成任何指令，只是返回它已经对应的那个 Value。本章能被引用的名字只有函数参数，所以查到的就是函数的某个参数（IR 里的 `%a`、`%b`）。

这里又是 `std::map` 的 `[]`：查不到时会插入一个空指针再返回。结果是对的（返回 nullptr 就报错），只是会往表里留一个空条目。

### 二元运算

```cpp
Value *BinaryExprAST::codegen() {
  // 先递归生成左右两边，拿到两个 Value
  Value *L = LHS->codegen();
  Value *R = RHS->codegen();
  if (!L || !R)
    return nullptr;            // 任一边出错，往上传

  switch (Op) {
  case '+':
    return Builder->CreateFAdd(L, R, "addtmp");   // F = floating point，浮点加
  case '-':
    return Builder->CreateFSub(L, R, "subtmp");
  case '*':
    return Builder->CreateFMul(L, R, "multmp");
  case '<':
    // 浮点比较，结果是 i1（1 位整数，即布尔值）
    L = Builder->CreateFCmpULT(L, R, "cmptmp");
    // Kaleidoscope 只有 double，所以把 i1 的 0/1 转成 double 的 0.0/1.0
    return Builder->CreateUIToFP(L, Type::getDoubleTy(*TheContext), "booltmp");
  default:
    return LogErrorV("invalid binary operator");
  }
}
```

这段代码的结构和第 2 章 `ParseBinOpRHS` 合并节点时一一对应：**先处理孩子，再处理自己**。这是树的后序遍历。

### 函数调用

```cpp
Value *CallExprAST::codegen() {
  // 按名字在 Module 里找被调函数（之前 def 或 extern 过的）
  Function *CalleeF = TheModule->getFunction(Callee);
  if (!CalleeF)
    return LogErrorV("Unknown function referenced");

  // 参数个数要和函数声明一致
  if (CalleeF->arg_size() != Args.size())
    return LogErrorV("Incorrect # arguments passed");

  // 逐个生成实参
  std::vector<Value *> ArgsV;
  for (unsigned i = 0, e = Args.size(); i != e; ++i) {
    ArgsV.push_back(Args[i]->codegen());
    if (!ArgsV.back())
      return nullptr;
  }

  // 生成 call 指令，它的结果就是这次调用的返回值
  return Builder->CreateCall(CalleeF, ArgsV, "calltmp");
}
```

之前你问过「参数个数和函数定义是否匹配在哪里检查」，就是这里的两个 `if`：函数不存在、参数个数不对，都在 codegen 时才发现。

### 要点和扩展

- **指令名字只是提示**：`"addtmp"`、`"multmp"` 这些字符串只用来让打印出的 IR 好读。名字重复时 LLVM 会自动加数字后缀，所以 3.5 节会看到 `%multmp`、`%multmp1`、`%multmp2`。去掉这些名字，IR 照样正确，只是会显示成 `%0`、`%1`。
- **为什么是 `uitofp` 而不是 `sitofp`**：`i1` 只有一位。按无符号解释（u = unsigned），1 就是 1，转出来是 1.0；按有符号解释（s = signed），唯一的那一位是符号位，1 会被当成 −1，转出来是 −1.0。官方教程特意提醒了这一点。
- **`ULT` 的 U 是 unordered**：浮点比较要考虑 NaN。`ult` 的意思是「无序（任一边是 NaN）或小于」时为真；对应的 `olt`（ordered）是「两边都不是 NaN 且小于」时为真。教程用了 `ULT`，所以 `NaN < 1` 在 Kaleidoscope 里会得到 1.0。
- **调用约定**：`CreateCall` 默认用 C 语言的调用约定，所以 Kaleidoscope 可以直接调用 C 标准库函数，比如 `extern sin(x);` 之后就能调 `sin`。第 4 章 JIT 运行时会真正用到这一点。

**对 payoff 脚本的启示**：`max(S - K, 0)` 这种内建函数，在 CallExprAST::codegen 里可以特殊处理：识别到名字是 `max` 时，不去 `getFunction`，而是直接生成 `fcmp` + `select`。这样生成的代码没有函数调用，在 GPU 上也没有分支。`exp`、`log` 这类数学函数则走正常的 call：CPU 上链接 libm，GPU 上链接 NVIDIA 的 libdevice。注意 NaN 的处理也要想清楚：用 `ult` 还是 `olt`，会影响路径数据里出现 NaN 时 payoff 的结果。

## 3.4 函数 codegen：先造声明，再填函数体

原型的 codegen 造出一个只有签名、没有函数体的函数（即声明）；函数定义的 codegen 在这个声明里建一个基本块，生成函数体的指令，最后加一条 `ret`。

### 原型：造一个函数声明

```cpp
Function *PrototypeAST::codegen() {
  // 函数类型：N 个 double 参数，返回 double，比如 double(double, double)
  std::vector<Type *> Doubles(Args.size(), Type::getDoubleTy(*TheContext));
  FunctionType *FT =
      FunctionType::get(Type::getDoubleTy(*TheContext),   // 返回类型
                        Doubles,                           // 参数类型列表
                        false);                            // false = 不是变长参数（不像 printf）

  // 在 Module 里创建这个函数。ExternalLinkage：模块外部也能看到它
  Function *F =
      Function::Create(FT, Function::ExternalLinkage, Name, TheModule.get());

  // 给参数起名字（不起也正确，只是 IR 里会显示成 %0、%1）
  unsigned Idx = 0;
  for (auto &Arg : F->args())
    Arg.setName(Args[Idx++]);

  return F;
}
```

`std::vector<Type *> Doubles(Args.size(), ...)` 是 vector 的一个构造函数：生成 `Args.size()` 个元素，每个都是 double 类型。只有 extern 时，调用到这里就结束了，打印出来就是一行 `declare double @cos(double)`。

### 函数定义：在声明里填函数体

```cpp
Function *FunctionAST::codegen() {
  // ① 先看 Module 里是不是已经有这个函数（比如之前 extern 过）
  Function *TheFunction = TheModule->getFunction(Proto->getName());

  // 没有就用原型新造一个声明
  if (!TheFunction)
    TheFunction = Proto->codegen();

  if (!TheFunction)
    return nullptr;

  // ② 已经有函数体了（empty() 为假），说明重复定义
  if (!TheFunction->empty())
    return (Function *)LogErrorV("Function cannot be redefined.");

  // ③ 新建一个名为 entry 的基本块，并把 Builder 的「笔」放到这里
  BasicBlock *BB = BasicBlock::Create(*TheContext, "entry", TheFunction);
  Builder->SetInsertPoint(BB);

  // ④ 把参数登记到符号表：函数体里引用参数名时就能查到
  NamedValues.clear();
  for (auto &Arg : TheFunction->args())
    NamedValues[std::string(Arg.getName())] = &Arg;

  // ⑤ 生成函数体：递归调用整棵表达式树的 codegen
  if (Value *RetVal = Body->codegen()) {
    Builder->CreateRet(RetVal);          // 函数体的值就是返回值
    verifyFunction(*TheFunction);        // 检查生成的 IR 是否自洽
    return TheFunction;
  }

  // ⑥ 函数体生成失败：把半成品函数从 Module 里删掉
  TheFunction->eraseFromParent();
  return nullptr;
}
```

### 要点和扩展

- **`SetInsertPoint` 是关键**：之后所有 `Builder->CreateXxx` 生成的指令都会追加到 `entry` 块末尾。所以第 ⑤ 步递归生成的所有指令，都会按生成顺序排在这个块里。
- **`NamedValues.clear()`**：每个函数有自己的作用域，开始新函数前清空上一个函数的参数。
- **`verifyFunction`**：检查比如「基本块是否以跳转/返回结尾」「类型是否匹配」。它在发现问题时返回 true，但教程没有用这个返回值。调试自己的 codegen 时，可以写成 `verifyFunction(*TheFunction, &errs())`，把具体问题打印出来。
- **`eraseFromParent`**：把函数从它的「父容器」（Module）里删掉并释放。这样用户把函数体写错后，可以重新 `def` 同名函数，不会卡在「已定义」上。

### 一个已知 bug：extern 在前、参数名不同

官方教程自己指出了这个 bug，并把修复留作练习。用本文件夹的代码实际跑一下：

```
ready> extern foo2(a);
Read extern: declare double @foo2(double)
ready> def foo2(b) b;
Error: Unknown variable name
```

原因：`def foo2(b)` 时，第 ① 步 `getFunction` 找到了 extern 造的声明，直接拿来用。但这个声明的参数名是 extern 时起的 `a`，第 ④ 步登记到符号表的也是 `a`。函数体里引用的 `b` 自然查不到。

更糟的是第 ⑥ 步：`eraseFromParent` 把整个 `foo2` 删掉了，连原来 extern 的声明也一起没了。模块最后打印时，`foo2` 已经不存在。

修法的思路：复用已有声明时，先检查参数个数是否一致，再把参数重新命名成定义里的名字（定义的参数名可以通过给 `PrototypeAST` 加一个取参数名的方法拿到）。这个写成练习放在本章末尾。

**对 payoff 脚本的启示**：`FunctionAST::codegen` 就是你们未来「生成 payoff 入口函数」的模板：造一个签名（比如 `double payoff(double* path, ...)`），建 entry 块，把参数登记到符号表，递归生成脚本主体，最后 ret 并 verify。编译到 GPU 时，外面再包一层 kernel：每个线程算出自己负责哪条路径，调用这个入口函数，把结果写回数组。另外，生产系统里 `verifyFunction` 的结果一定要检查：生成了不自洽的 IR 却继续编译，出问题时会非常难查。

## 3.5 驱动程序改动和示例输出：逐行读懂 IR

驱动程序的改动很小：解析成功后不再只打印一句 "Parsed ..."，而是调用 `codegen()` 并把生成的 IR 打印出来。

```cpp
static void HandleDefinition() {
  if (auto FnAST = ParseDefinition()) {        // 第 2 章只判断成败，现在把 AST 保存下来
    if (auto *FnIR = FnAST->codegen()) {       // 生成 IR
      fprintf(stderr, "Read function definition:");
      FnIR->print(errs());                     // errs()：LLVM 的标准错误输出流
      fprintf(stderr, "\n");
    }
  } else {
    getNextToken();
  }
}

// HandleExtern 同理，调用的是 ProtoAST->codegen()

static void HandleTopLevelExpression() {
  if (auto FnAST = ParseTopLevelExpr()) {
    if (auto *FnIR = FnAST->codegen()) {
      fprintf(stderr, "Read top-level expression:");
      FnIR->print(errs());
      fprintf(stderr, "\n");
      FnIR->eraseFromParent();   // 打印完就删掉 __anon_expr，否则下一个顶层表达式会重名
    }
  } else {
    getNextToken();
  }
}

int main() {
  ...
  InitializeModule();            // 新增：创建 Context / Module / Builder
  MainLoop();
  TheModule->print(errs(), nullptr);   // 新增：退出前打印整个模块
  return 0;
}
```

### 实际运行结果

下面的输出都是用 `Chapter3/toy.cpp` 实际编译运行得到的（LLVM 18），只去掉了提示符。

**1. 常量折叠：`4+5;`**

```llvm
define double @__anon_expr() {
entry:
  ret double 9.000000e+00
}
```

IR 里没有 `fadd`，直接返回 9。这是 IRBuilder 自带的**常量折叠**：生成 `CreateFAdd(4.0, 5.0)` 时，它发现两边都是常量，就当场算出结果，不生成指令。这是本章唯一的「优化」，其他优化要等第 4 章。

**2. 普通函数：`def foo(a b) a*a + 2*a*b + b*b;`**

```llvm
define double @foo(double %a, double %b) {
entry:
  %multmp = fmul double %a, %a                 ; a*a
  %multmp1 = fmul double 2.000000e+00, %a      ; 2*a
  %multmp2 = fmul double %multmp1, %b          ; (2*a)*b
  %addtmp = fadd double %multmp, %multmp2      ; a*a + 2*a*b
  %multmp3 = fmul double %b, %b                ; b*b
  %addtmp4 = fadd double %addtmp, %multmp3     ; (a*a + 2*a*b) + b*b
  ret double %addtmp4
}
```

可以看到三件事：同名指令自动加了后缀（`%multmp1`、`%multmp2`……）；`2*a*b` 是左结合的 `(2*a)*b`，正是第 2 章 `TokPrec + 1` 的效果；指令顺序就是树的后序遍历顺序。

**3. 函数调用和递归：`def bar(a) foo(a, 4.0) + bar(31337);`**

```llvm
define double @bar(double %a) {
entry:
  %calltmp = call double @foo(double %a, double 4.000000e+00)
  %calltmp1 = call double @bar(double 3.133700e+04)    ; 调用自己
  %addtmp = fadd double %calltmp, %calltmp1
  ret double %addtmp
}
```

函数体里调用 `bar` 自己也没问题：第 ① 步已经把 `bar` 的声明放进了 Module，生成函数体时 `getFunction("bar")` 就能找到。（当然这个函数真跑起来会无限递归。）

**4. extern 和调用库函数：`extern cos(x);` 然后 `cos(1.234);`**

```llvm
declare double @cos(double)          ; 只有声明，没有函数体

define double @__anon_expr() {
entry:
  %calltmp = call double @cos(double 1.234000e+00)
  ret double %calltmp
}
```

这里没有常量折叠：IRBuilder 不知道 `cos` 是什么，只能生成 call。第 4 章加上优化后，LLVM 认得出这是 C 库的 `cos`，这类调用就有可能被优化处理。

**5. 比较：`def cmp(a b) a < b;`**

```llvm
define double @cmp(double %a, double %b) {
entry:
  %cmptmp = fcmp ult double %a, %b             ; 结果是 i1
  %booltmp = uitofp i1 %cmptmp to double       ; 0/1 → 0.0/1.0
  ret double %booltmp
}
```

**6. 出错的情况**

| 输入 | 输出 | 哪里报的错 |
| --- | --- | --- |
| `x;` | Error: Unknown variable name | 顶层表达式没有参数，`VariableExprAST::codegen` 查不到 `x` |
| `foo(1);` | Error: Incorrect # arguments passed | `foo` 声明了 2 个参数，`CallExprAST::codegen` 拦下 |
| `extern foo2(a);` 后 `def foo2(b) b;` | Error: Unknown variable name | 3.4 节的已知 bug |

程序退出时会把整个模块打印一遍，开头是 `; ModuleID = 'my cool jit'`，后面是所有留下的函数：`foo`、`bar`、`cos` 的声明、`cmp`。两个 `__anon_expr` 已经打印完就删掉了；`foo2` 因为那个 bug 也不在里面。

### 要点和扩展

- **没有优化的 IR 很「笨」**：比如 `foo` 里 `a*a + 2*a*b + b*b`，优化器可以重排或合并一些运算。但浮点运算不满足结合律，默认不允许随意重排，除非开启 fast-math 之类的标志。
- **每次提示符出现两次**（`ready> ready>`）：因为每行末尾的 `;` 也要经过一轮 MainLoop，和第 2 章解释过的现象一样。

**对 payoff 脚本的启示**：最后一点对你们很重要。定价引擎要做 CPU/GPU 对账，就必须控制好哪些浮点优化是允许的：FMA 融合、重新结合、对 NaN 的假设，都会让结果在最后几位上不同。LLVM 里这些都可以在指令级别用 fast-math flags 精确控制，这是用 LLVM 而不是拼 CUDA 源码的一个实际好处。

## 在 Mac 上编译运行

从这一章起要链接 LLVM 库，用 `llvm-config` 生成编译和链接参数。在 `Chapter3` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs core) \
  -o toy
./toy
```

- `--cxxflags`：头文件路径和 C++ 标准等编译参数。
- `--ldflags --system-libs`：库文件路径和 LLVM 依赖的系统库。
- `--libs core`：只链接 LLVM 的 core 组件（IR 相关的类）。第 4 章加 JIT 后，这里会变成 `core orcjit native`。

如果报找不到系统头文件，加上 `-isysroot $(xcrun --show-sdk-path)`。想看某个参数展开后是什么，可以单独运行 `$LLVM/bin/llvm-config --cxxflags`。

试验时可以把输入写进文件，一次性喂给程序，比交互式输入方便：

```bash
printf 'def foo(a b) a*a + 2*a*b + b*b;\nextern cos(x);\ncos(1.234);\n' | ./toy
```

## 小结与练习

第 3 章做完，每个函数定义、extern 和顶层表达式都能变成 LLVM IR 并打印出来。下一章加上优化和 JIT，让这些 IR 真正跑起来，输入 `4+5;` 就能得到 9。

### 一句话记住每个概念

- **LLVM IR**：有类型、与硬件无关的汇编；`@` 是全局名字，`%` 是局部值。
- **SSA**：每个值只赋值一次；在 LLVM 的 C++ API 里，一个值就是一个 `Value *`。
- **codegen()**：后序遍历 AST，先生成孩子，再用孩子的 Value 生成自己的指令。
- **四个全局对象**：Context 管核心数据，Module 装函数，IRBuilder 写指令，NamedValues 查名字。
- **所有权**：AST 归 parser 的 unique_ptr 树，IR 归 Module；codegen 返回的是借用的裸指针。

### 常见疑问

- **为什么没有「变量」指令**：SSA 里名字只是对某个 Value 的引用。本章的变量只有函数参数，引用参数就是直接用那个参数 Value，不需要任何指令。
- **IRBuilder 怎么知道指令插到哪里**：靠 `SetInsertPoint(BB)`。之后所有 `CreateXxx` 都追加到这个基本块末尾，直到下次改变插入点。
- **`(Function *)LogErrorV(...)` 是什么写法**：C 风格的类型转换。`LogErrorV` 返回 `Value *` 类型的空指针，而 `FunctionAST::codegen` 要返回 `Function *`，这里强行转换一下。反正是 nullptr，转换没有风险；更规范的写法是再写一个返回 `Function *` 的错误函数。

### 对 payoff 脚本的启示

这一章和你们的项目最直接相关。你们现在的 AST 解释器里，大概有一个 `eval(node)`，对每种节点当场算出一个 double。本章的 `codegen()` 和它结构完全一样，只是返回的不是 double，而是一个「将来会算出这个 double 的指令」（`Value *`）。所以第一步可以是：对照解释器的每个 case，写出对应的 IRBuilder 调用，先只覆盖算术、比较和 `max`/`min` 这些最常用的节点，用解释器的结果对账。

### 动手练习

- [ ] 编译运行第 3 章代码，把 3.5 节的输入试一遍，确认自己能对着 AST 解释每一行 IR。
- [ ] 输入 `def f(x) (1+2)*x;`，预测 IR 里会不会出现 `fadd`，再运行验证。（提示：常量折叠。）
- [ ] 加一个 `/` 运算符：优先级表加一行，`BinaryExprAST::codegen` 加一个 case，用 `CreateFDiv`。
- [ ] 修复 3.4 节的 extern bug：复用已有声明时，检查参数个数，并把参数重命名为定义里的名字。修好后 `extern foo2(a); def foo2(b) b;` 应该能正常生成。
- [ ] 把 `CreateFCmpULT` 换成 `CreateFCmpOLT`，看 IR 怎么变，想一想两者在路径数据出现 NaN 时的区别。
