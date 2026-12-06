# LLVM Kaleidoscope 教程精读 · 第 7 章：可变变量

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 7 章标签页（2026-12-05）。运行结果来自本文件夹的 `toy.cpp`，在 LLVM 20 上编译。

## 第 7 章概览：变量放进内存，让 LLVM 自己生成 phi

到第 6 章为止，Kaleidoscope 里的变量（函数参数、循环变量）都不能被修改。这是因为它们直接对应 SSA 值，而 SSA 值只能赋值一次。第 7 章加了两样东西：

```
x = x + 1                        ← 赋值运算符 =
var a = 1, b = 1, c in ...       ← 用户定义的局部变量
```

**有了可以修改的变量，前端生成 SSA 就不再那么直接了。** 想象一下：一个变量在 if 的两个分支里各被赋了不同的值，汇合之后它等于什么？前端得自己追踪每个变量在每个块里的最新值，在所有汇合点插入 phi。这很复杂，很容易写错。

LLVM 的答案是：**前端不用自己做**。每个可变变量在栈上分配一块内存（`alloca`），读变量就是 `load`，写变量就是 `store`。这样生成的 IR 本身就是合法的 SSA，因为 SSA 只约束寄存器值，不约束内存。然后交给 LLVM 的 **mem2reg** pass，它会自动把这些内存操作改写成寄存器上的 SSA 值，并在需要的地方插入 phi。

这正是第 5 章末尾说的「你不用很在意 phi」：Clang 编译 C/C++ 时也是这么做的，所有局部变量先一律放进栈上。

讲解参考 [官方第 7 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl07.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

**对 payoff 脚本的启示**：**这是和你们项目最相关的一章。** payoff 脚本里的状态变量（是否已敲入、累计的均价、路径上的最大值）都是在循环里不断更新的可变变量。本章的做法就是 codegen 处理状态变量的模板：统一 alloca + load/store，让 mem2reg 去管 SSA。

## 7.3 内存和 mem2reg

### 三条内存指令

```llvm
%x = alloca double              ; 在栈上分配一个 double 大小的空间，%x 是指向它的指针
store double 1.0, ptr %x        ; 把 1.0 写进去
%v = load double, ptr %x        ; 读出来，得到一个新的 SSA 值 %v
store double 2.0, ptr %x        ; 再写一次，内存里的内容变成 2.0
```

`%x` 这个指针本身只赋值一次，符合 SSA；指针指向的内存可以被反复写。这就是「`a = 2.0` 然后 `a = 3.0`」在运行时是一块内存被覆盖。

### mem2reg 做了什么

mem2reg（memory to register）把满足条件的 alloca 整个消掉：每个 load 替换成「当时最新写入的那个值」，遇到控制流汇合的地方自动插入 phi。下面是本章迭代版斐波那契的实际输出（源码见「实际运行结果」一节）。

**mem2reg 之前**（codegen 原样输出）：

```llvm
define double @fibi(double %x) {
entry:
  %i = alloca double, align 8          ; 每个变量一个 alloca，全都在 entry 块开头
  %c = alloca double, align 8
  %b = alloca double, align 8
  %a = alloca double, align 8
  %x1 = alloca double, align 8          ; 连函数参数 x 也有一个
  store double %x, ptr %x1, align 8
  store double 1.000000e+00, ptr %a, align 8
  store double 1.000000e+00, ptr %b, align 8
  store double 0.000000e+00, ptr %c, align 8
  store double 3.000000e+00, ptr %i, align 8
  br label %loop
loop:                                             ; preds = %loop, %entry
  %a2 = load double, ptr %a, align 8    ; 每次用到变量都从内存里读
  %b3 = load double, ptr %b, align 8
  %addtmp = fadd double %a2, %b3
  store double %addtmp, ptr %c, align 8  ; 每次赋值都写回内存
  %b4 = load double, ptr %b, align 8
  store double %b4, ptr %a, align 8
  %binop = call double @"binary:"(double %addtmp, double %b4)
  %c5 = load double, ptr %c, align 8
  store double %c5, ptr %b, align 8
  %binop6 = call double @"binary:"(double %binop, double %c5)
  %i7 = load double, ptr %i, align 8
  %x8 = load double, ptr %x1, align 8
  %cmptmp = fcmp ult double %i7, %x8
  %booltmp = uitofp i1 %cmptmp to double
  %i9 = load double, ptr %i, align 8
  %nextvar = fadd double %i9, 1.000000e+00
  store double %nextvar, ptr %i, align 8
  %loopcond = fcmp one double %booltmp, 0.000000e+00
  br i1 %loopcond, label %loop, label %afterloop
afterloop:                                        ; preds = %loop
  %b10 = load double, ptr %b, align 8
  %binop11 = call double @"binary:"(double 0.000000e+00, double %b10)
  ret double %binop11
}
```

**mem2reg（及其他优化）之后**：

```llvm
entry:
  br label %loop                      ; alloca、load、store 全部消失
loop:
  %a.0 = phi double [ 1.000000e+00, %entry ], [ %b.0, %loop ]       ; mem2reg 自动插入的 phi
  %b.0 = phi double [ 1.000000e+00, %entry ], [ %addtmp, %loop ]
  %i.0 = phi double [ 3.000000e+00, %entry ], [ %nextvar, %loop ]
  %addtmp = fadd double %a.0, %b.0
  ...
```

前端一个 phi 都没写，最终的 IR 里却有三个，和第 5 章手写 phi 的循环长得一样。

### 把 mem2reg 加进流水线

```cpp
#include "llvm/Transforms/Utils/Mem2Reg.h"
...
  TheFPM->addPass(PromotePass());        // 新增：mem2reg，放在最前面
  TheFPM->addPass(InstCombinePass());
  TheFPM->addPass(ReassociatePass());
  TheFPM->addPass(GVNPass());
  TheFPM->addPass(SimplifyCFGPass());
```

在代码里它叫 `PromotePass`（把内存「提升」成寄存器）。放在最前面是因为，后面的 pass 在寄存器形式的 SSA 上更容易发挥作用。

### 要点和扩展

- **mem2reg 的条件**：核心是：alloca 要在函数的 entry 块里；只用来 load 和 store，地址不能「逃逸」（比如传给别的函数）；只处理标量类型。不满足条件的 alloca 就留在栈上，结果依然正确，只是慢一些。
- **为什么 alloca 要放在 entry 块**：entry 块里的 alloca 在函数开始时只执行一次。如果放在循环里，每轮循环都会在栈上再分配一块，栈会越来越大。
- **SSA 的两层含义**：「编译期是换指针、运行时是覆盖内存」在这里合拢了：前端生成的是「覆盖内存」的写法，mem2reg 把它翻译成「每个新值一个 SSA 名字」的写法，后端再把这些 SSA 值分配到寄存器上。

## 7.4–7.5 把现有变量改成可变的

第一步还没有加任何新语法，只是把已有的两类变量（函数参数、for 的循环变量）改成「存在内存里」。

### 符号表存的东西变了

```cpp
// 以前：名字 → 变量的值（一个 SSA 值）
static std::map<std::string, Value *> NamedValues;
// 现在：名字 → 变量所在的内存（一个 alloca 指令）
static std::map<std::string, AllocaInst *> NamedValues;
```

### 一个工具函数：在 entry 块开头建 alloca

```cpp
/// 在函数 entry 块的最开头创建一个 alloca
static AllocaInst *CreateEntryBlockAlloca(Function *TheFunction, StringRef VarName) {
  // 临时建一个 IRBuilder，光标放在 entry 块的第一条指令之前
  IRBuilder<> TmpB(&TheFunction->getEntryBlock(), TheFunction->getEntryBlock().begin());
  return TmpB.CreateAlloca(Type::getDoubleTy(*TheContext), nullptr, VarName);
}
```

这就是第 3 章说过的「临时新建一个 IRBuilder，把它的光标放到 entry 的最前面，用完就丢」。不管主 Builder 的光标当时在哪个块（比如在循环里），alloca 都会被放到 entry 块里，满足 mem2reg 的条件，也不会打扰主 Builder。

### 读变量：变成一条 load

```cpp
Value *VariableExprAST::codegen() {
  AllocaInst *A = NamedValues[Name];          // 查到的是变量的内存地址
  if (!A)
    return LogErrorV("Unknown variable name");
  // 从内存里读出当前值
  return Builder->CreateLoad(A->getAllocatedType(), A, Name.c_str());
}
```

以前变量不生成任何指令，现在每次引用都生成一条 `load`。`getAllocatedType()` 是这块内存里放的类型（double），`load` 需要知道读出来的是什么类型。

### 函数参数：进函数先拷贝到栈上

```cpp
  NamedValues.clear();
  for (auto &Arg : TheFunction->args()) {
    AllocaInst *Alloca = CreateEntryBlockAlloca(TheFunction, Arg.getName());  // 给参数分配一块内存
    Builder->CreateStore(&Arg, Alloca);                                       // 把传进来的值存进去
    NamedValues[std::string(Arg.getName())] = Alloca;                         // 符号表登记的是内存
  }
```

这样参数也可以被赋值了。引用参数时，读的是这块内存，而不是原始的参数值。

### for 循环：不再手写 phi

```cpp
Value *ForExprAST::codegen() {
  Function *TheFunction = Builder->GetInsertBlock()->getParent();
  AllocaInst *Alloca = CreateEntryBlockAlloca(TheFunction, VarName);   // 循环变量的内存

  Value *StartVal = Start->codegen();
  if (!StartVal)
    return nullptr;
  Builder->CreateStore(StartVal, Alloca);         // 初始值存进去
  ...
  // 循环体、步长、条件的生成和第 5 章一样
  ...
  // 重新读出当前值，加步长，写回去。重新读是因为循环体里可能已经改了它
  Value *CurVar = Builder->CreateLoad(Alloca->getAllocatedType(), Alloca, VarName.c_str());
  Value *NextVar = Builder->CreateFAdd(CurVar, StepVal, "nextvar");
  Builder->CreateStore(NextVar, Alloca);
  ...
}
```

和第 5 章相比，整个 phi 的处理（先填一个来源、再补另一个）都不见了，取而代之的是一次 store 和一组 load/add/store。代码更简单，而且天然支持「循环体里修改循环变量」。当然，mem2reg 最后会把它们还原成和第 5 章一样的 phi。

## 7.6 赋值运算符 =

变量存在内存里之后，赋值就是一条 `store`。语法上，`=` 被当成一个优先级很低的二元运算符：

```cpp
  // main() 里登记优先级
  BinopPrecedence['='] = 2;     // 比 < (10)、+ (20)、* (40) 都低
```

这样 `x = a + b` 会被解析成 `x = (a + b)`。parser 不用改一行，优先级表又派上了用场。

codegen 就要特殊处理了，因为 `=` 的左边不能当成普通表达式来生成：我们要的是变量的**地址**，不是它的值。

```cpp
Value *BinaryExprAST::codegen() {
  // = 要特殊处理：左边不生成代码
  if (Op == '=') {
    // 左边必须是一个变量。把 LHS 当成 VariableExprAST，直接取它的名字
    VariableExprAST *LHSE = static_cast<VariableExprAST *>(LHS.get());
    if (!LHSE)
      return LogErrorV("destination of '=' must be a variable");

    Value *Val = RHS->codegen();              // 先生成右边
    if (!Val)
      return nullptr;

    AllocaInst *Alloca = NamedValues[LHSE->getName()];   // 查左边变量的内存
    if (!Alloca)
      return LogErrorV("Unknown variable name");

    Builder->CreateStore(Val, Alloca);        // 写进去
    return Val;                               // 赋值表达式的值就是右边的值
  }

  Value *L = LHS->codegen();                  // 其他运算符照旧
  ...
}
```

赋值表达式有值（就是右边的值），所以可以用括号连写：`a = (b = 3)`。注意括号不能省：`=` 和其他二元运算符一样是左结合的，`a = b = 3` 会被解析成 `(a = b) = 3`，左边不是变量，就出问题了（见下文）。

### 一个隐患：`static_cast` 不做检查

代码里的 `if (!LHSE)` 其实**永远不会成立**。`static_cast` 只是告诉编译器「把这个指针当成 `VariableExprAST *`」，它不会在运行时检查对象的实际类型。如果左边实际上是一个 `NumberExprAST`（比如输入 `1 = 2`），得到的指针并不是空的，之后调用 `getName()` 就是未定义行为。

代码注释里也说了：LLVM 默认关闭了 C++ 的 RTTI（运行时类型信息），所以不能用 `dynamic_cast` 做这个检查。比较稳妥的办法，是给 AST 节点加一个「种类」字段，或者在 parser 阶段就检查 `=` 左边是不是变量。LLVM 自己的 `isa<>`/`dyn_cast<>`，就是用「种类字段」实现的，不依赖 RTTI。

## 7.7 用户定义的局部变量：var/in

```
var a = 1, b = 1, c in 表达式
    └───── 变量列表 ───┘    └ 在这个表达式里，a、b、c 可用
```

可以声明多个变量，初始值可选（不写就是 0.0）。和 for 一样，`var/in` 也是一个表达式，它的值是 `in` 后面那个表达式的值。

### AST

```cpp
class VarExprAST : public ExprAST {
  // 变量列表：每一项是 (变量名, 初始值表达式)，初始值可以是空指针
  std::vector<std::pair<std::string, std::unique_ptr<ExprAST>>> VarNames;
  std::unique_ptr<ExprAST> Body;      // in 后面的表达式
public:
  VarExprAST(std::vector<std::pair<std::string, std::unique_ptr<ExprAST>>> VarNames,
             std::unique_ptr<ExprAST> Body)
      : VarNames(std::move(VarNames)), Body(std::move(Body)) {}
  Value *codegen() override;
};
```

`std::pair<A, B>` 是把两个值组合在一起的标准库类型，用 `.first` 和 `.second` 访问。遍历 `std::map` 时得到的 `it->first`、`it->second`，就是这个类型。

### parser（节选）

```cpp
/// varexpr ::= 'var' identifier ('=' expression)? (',' identifier ('=' expression)?)* 'in' expression
static std::unique_ptr<ExprAST> ParseVarExpr() {
  getNextToken();                                // 吃掉 var
  std::vector<std::pair<std::string, std::unique_ptr<ExprAST>>> VarNames;
  ...
  while (true) {
    std::string Name = IdentifierStr;
    getNextToken();

    std::unique_ptr<ExprAST> Init = nullptr;     // 可选的初始值
    if (CurTok == '=') {
      getNextToken();
      Init = ParseExpression();
      if (!Init)
        return nullptr;
    }
    VarNames.push_back(std::make_pair(Name, std::move(Init)));

    if (CurTok != ',')                           // 没有逗号了，变量列表结束
      break;
    getNextToken();
    ...
  }
  // 接着吃掉 in，解析 Body，和 for 一样
  ...
}
```

解析初始值时，这里的 `=` 不是赋值运算符，而是 `var` 语法里的一个分隔符，由 `ParseVarExpr` 自己吃掉。

### codegen

```cpp
Value *VarExprAST::codegen() {
  std::vector<AllocaInst *> OldBindings;           // 记下被遮住的外层同名变量
  Function *TheFunction = Builder->GetInsertBlock()->getParent();

  for (unsigned i = 0, e = VarNames.size(); i != e; ++i) {
    const std::string &VarName = VarNames[i].first;
    ExprAST *Init = VarNames[i].second.get();

    // ① 先生成初始值，再把变量放进作用域。这样初始值里引用同名变量时，
    //    指的是外层的那个：var a = 1 in (var a = a in ...) 里第二个 a 的初始值是外层的 a
    Value *InitVal;
    if (Init) {
      InitVal = Init->codegen();
      if (!InitVal)
        return nullptr;
    } else {
      InitVal = ConstantFP::get(*TheContext, APFloat(0.0));   // 没写初始值就是 0.0
    }

    // ② 分配内存、存入初始值
    AllocaInst *Alloca = CreateEntryBlockAlloca(TheFunction, VarName);
    Builder->CreateStore(InitVal, Alloca);

    // ③ 保存旧绑定，登记新绑定
    OldBindings.push_back(NamedValues[VarName]);
    NamedValues[VarName] = Alloca;
  }

  // ④ 所有变量都在作用域里了，生成 Body
  Value *BodyVal = Body->codegen();
  if (!BodyVal)
    return nullptr;

  // ⑤ 离开作用域：恢复旧绑定
  for (unsigned i = 0, e = VarNames.size(); i != e; ++i)
    NamedValues[VarNames[i].first] = OldBindings[i];

  return BodyVal;
}
```

### 要点和扩展

- **这就是「作用域栈」的简化版**：真实语言需要嵌套的作用域。`OldBindings` 就是「进入时保存、离开时恢复」。因为 codegen 本身是递归的，每一层 `var/in` 的 `OldBindings` 存在各自的函数调用里，调用栈就充当了作用域栈。
- **一个小缺陷**：恢复时，如果外层本来没有同名变量，`OldBindings[i]` 是空指针，恢复后符号表里会留下一个「名字 → 空指针」的条目。查找时空指针会被当成「不存在」，所以结果是对的。第 5 章的 for 循环用 `erase` 处理了这种情况，这里没有。
- **出错时作用域没有恢复**：如果 Body 生成失败，函数直接 `return nullptr`，符号表里还留着这些变量。不过整个函数定义都会失败，下一个函数开始时又会 `clear()`，所以影响不大。这是「失败路径要恢复状态」的又一个例子。

## 实际运行结果

### 1. 迭代版斐波那契

官方教程用这个例子展示可变变量。还要先定义第 6 章的顺序运算符 `:`：

```
def binary : 1 (x y) y;
def fibi(x)
  var a = 1, b = 1, c in
  (for i = 3, i < x in
     c = a + b :
     a = b :
     b = c) :
  b;
fibi(10);
```

优化后完整的 IR：

```llvm
define double @fibi(double %x) {
entry:
  br label %loop
loop:                                             ; preds = %loop, %entry
  %a.0 = phi double [ 1.000000e+00, %entry ], [ %b.0, %loop ]
  %b.0 = phi double [ 1.000000e+00, %entry ], [ %addtmp, %loop ]
  %i.0 = phi double [ 3.000000e+00, %entry ], [ %nextvar, %loop ]
  %addtmp = fadd double %a.0, %b.0                                   ; c = a + b
  %binop = call double @"binary:"(double %addtmp, double %b.0)      ; 第一个 :
  %binop6 = call double @"binary:"(double %binop, double %addtmp)   ; 第二个 :
  %cmptmp = fcmp ult double %i.0, %x
  %nextvar = fadd double %i.0, 1.000000e+00
  br i1 %cmptmp, label %loop, label %afterloop
afterloop:                                        ; preds = %loop
  %binop11 = call double @"binary:"(double 0.000000e+00, double %addtmp)
  ret double %binop11
}
```

```
Evaluated to 55.000000
```

几个值得注意的地方：

- **变量 `c` 彻底消失了**：`c = a + b` 之后 `b = c`，mem2reg 发现 `b` 的新值就是 `%addtmp`，根本不需要单独给 `c` 一个名字。`a = b` 也变成了 phi 里的 `[ %b.0, %loop ]`。
- **参数 `x` 的 alloca 也没了**：条件里直接用的是原始参数 `%x`。
- **`binary:` 的调用都还在**：优化器不知道外部函数有没有副作用，不敢删；又没有内联 pass，没法把它展开。所以哪怕 `binary:` 只是 `ret %y`，每次还是真的调用了。
- **和第 5 章手写 phi 的循环对比**：结构几乎一样。前端代码却简单得多，还多支持了任意赋值。

### 2. 给参数赋值：`def test(x) x = x + 1 : x * 2;`

```llvm
define double @test(double %x) {
entry:
  %addtmp = fadd double %x, 1.000000e+00         ; x = x + 1
  %multmp = fmul double %addtmp, 2.000000e+00    ; x * 2，用的是赋值之后的 x
  %binop = call double @"binary:"(double %addtmp, double %multmp)
  ret double %binop
}
```

```
test(5);  →  Evaluated to 12.000000
```

(5 + 1) × 2 = 12。参数先被修改，后面的乘法读到的是修改后的值。

## 小结与练习

第 7 章教的是一个所有真实编译器都在用的技巧：**前端用内存表示可变变量，把「生成 SSA」这件难事交给 mem2reg。** 到这里，Kaleidoscope 的语言部分就全部完成了，第 8、9 章讲的是工具链：生成目标文件和调试信息。

### 一句话记住每个概念

- **alloca / load / store**：栈上分配一块内存 / 读 / 写；SSA 只约束寄存器值，不约束内存。
- **mem2reg（PromotePass）**：把简单的 alloca 变回 SSA 值，自动插入 phi。
- **alloca 放在 entry 块**：用一个临时 IRBuilder 放在 entry 开头，只分配一次，也满足 mem2reg 的条件。
- **赋值**：左边不求值，只取变量的 alloca，生成一条 store。
- **var/in**：进入时保存旧绑定、离开时恢复，就是最简单的嵌套作用域。

### 常见疑问

- **内存操作不是更慢吗**：优化前是的。但 mem2reg 之后，简单变量的 alloca、load、store 都会消失，和手写 phi 的结果一样快。这就是为什么没有优化的 C++ 程序（`-O0`）会慢很多：变量全都留在栈上。
- **调试器里为什么 `-O0` 更好用**：反过来看，`-O0` 时每个变量都有自己的内存，调试器随时能读到它的值；优化后变量可能只存在于寄存器里，甚至像上面的 `c` 一样彻底消失。这就是配置调试时要用 `-O0` 的原因。
- **数组和结构体怎么办**：mem2reg 只处理标量。数组和结构体的 alloca 需要另一个 pass（SROA，把聚合类型拆成标量再提升），它在 `-O1` 以上的标准流水线里。

### 对 payoff 脚本的启示

这一章几乎可以直接套到 codegen 里：

- **所有脚本变量（包括状态变量）统一用 alloca + load/store**，前端不用管 phi。一个敲入标志 `knockedIn`、一个累计和 `sum`，在事件循环里反复更新，生成的代码和 `fibi` 里的 `a`、`b` 是一样的。
- **GPU 上尤其重要**：留在栈上的变量，在 GPU 上会变成 local memory，实际是放在显存里的，比寄存器慢很多。mem2reg 把它们提升到寄存器，是 GPU 性能的前提。所以要保证 alloca 都在 entry 块、地址不逃逸；状态变量如果是数组，要确认 SROA 能把它拆开。
- **验证方法**：生成的 IR 优化后，检查还有没有剩余的 `alloca`。剩下的每一个，在 GPU 上都可能是性能隐患。

### 动手练习

- [ ] 编译运行第 7 章代码，把 `fibi` 和 `test` 跑一遍。
- [ ] 注释掉 `PromotePass` 一行（其他 pass 保留），看 `fibi` 的 IR 变成什么样。再只注释掉 `PromotePass` 以外的四个，看单靠 mem2reg 能做到哪一步。
- [ ] 输入 `1 = 2;`，观察会发生什么。然后修复 7.6 节说的 `static_cast` 问题：给 `ExprAST` 加一个虚函数 `virtual bool isVariable() const { return false; }`，在 `VariableExprAST` 里重写成返回 true，赋值前先检查。
- [ ] 用 `var/in` 和 for 写一个「亚式期权」风格的小例子：给定一组观测值（可以用一个简单的公式模拟），累加求平均，再算 `max(平均 - K, 0)`。观察优化后累加变量是不是变成了 phi。

## 在 Mac 上编译运行

和第 4–6 章一样，在 `Chapter7` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs core orcjit native) \
  -rdynamic -o toy
```
