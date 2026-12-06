# LLVM Kaleidoscope 教程精读 · 第 5 章：控制流（if 和 for）

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 5 章标签页（2026-12-05）。运行结果来自本文件夹的 `toy.cpp`，在 LLVM 20 上编译（JIT 头文件做了和第 4 章相同的两处适配）。文档里的两张控制流图在这里换成了文字版。

## 第 5 章概览：一个函数里终于有了多个基本块

第 5 章给 Kaleidoscope 加上 `if/then/else` 和 `for` 循环。语言变化不大，但 IR 层面是一个分水岭：**从这一章起，一个函数里会有多个基本块，codegen 要主动在块之间移动插入点，还要用 phi 节点在块的汇合处选择值。**

两个新结构都是**表达式**，有值：

```
def fib(x)
  if x < 3 then 1 else fib(x-1)+fib(x-2);      ← if 的值就是被选中那个分支的值

extern putchard(char);
def printstar(n)
  for i = 1, i < n, 1.0 in putchard(42);       ← for 的值永远是 0.0
```

每个新结构都要改四处：lexer 认识新关键字、AST 加新节点、parser 加新的解析函数、codegen 生成新的 IR。讲解参考 [官方第 5 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl05.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

**对 payoff 脚本的启示**：payoff 脚本离不开条件（障碍、触发）和循环（遍历事件日期）。这一章讲的「条件跳转 + phi」和「循环块 + phi」，就是 codegen 里控制流部分的标准做法。

## 5.2 if/then/else：前端的三处改动

### lexer：新增五个关键字

```cpp
enum Token {
  ...
  // control
  tok_if = -6,
  tok_then = -7,
  tok_else = -8,
  tok_for = -9,     // for 和 in 是给 5.3 节的循环用的
  tok_in = -10
};

// gettok() 里识别标识符的部分，和 def/extern 一样加几行判断
if (IdentifierStr == "if")   return tok_if;
if (IdentifierStr == "then") return tok_then;
if (IdentifierStr == "else") return tok_else;
if (IdentifierStr == "for")  return tok_for;
if (IdentifierStr == "in")   return tok_in;
```

### AST：一个新节点，三个子树

```cpp
/// if/then/else 表达式
class IfExprAST : public ExprAST {
  std::unique_ptr<ExprAST> Cond, Then, Else;   // 条件、then 分支、else 分支，都是任意表达式
public:
  IfExprAST(std::unique_ptr<ExprAST> Cond, std::unique_ptr<ExprAST> Then,
            std::unique_ptr<ExprAST> Else)
      : Cond(std::move(Cond)), Then(std::move(Then)), Else(std::move(Else)) {}
  Value *codegen() override;
};
```

### parser：又一个递归下降函数

```cpp
/// ifexpr ::= 'if' expression 'then' expression 'else' expression
static std::unique_ptr<ExprAST> ParseIfExpr() {
  getNextToken();                  // 吃掉 if

  auto Cond = ParseExpression();   // 条件
  if (!Cond)
    return nullptr;

  if (CurTok != tok_then)
    return LogError("expected then");
  getNextToken();                  // 吃掉 then

  auto Then = ParseExpression();   // then 分支
  if (!Then)
    return nullptr;

  if (CurTok != tok_else)
    return LogError("expected else");
  getNextToken();                  // 吃掉 else

  auto Else = ParseExpression();   // else 分支
  if (!Else)
    return nullptr;

  return std::make_unique<IfExprAST>(std::move(Cond), std::move(Then), std::move(Else));
}
```

最后在 `ParsePrimary` 的 switch 里加一个分支，看到 `tok_if` 就调用它：

```cpp
  case tok_if:
    return ParseIfExpr();
```

这就是第 2 章说的「语法长什么样，代码就长什么样」：`if 表达式 then 表达式 else 表达式`，对应代码就是三次 `ParseExpression` 加三次吃关键字。因为 if 是一个 primary，它可以出现在任何表达式能出现的地方，比如 `1 + if x then 2 else 3`。

注意这里 **else 不能省略**。因为 if 是表达式，必须有值，没有 else 的话，条件不成立时就不知道该返回什么。

## 5.2 if 的 codegen：条件跳转加 phi

CPU 没有「if」这种指令，只有「按条件跳到某个地方」。所以 if 要拆成几个基本块，用跳转连起来：

```
               ┌──────────────────────────┐
               │ entry                    │
               │ 算条件，br i1 条件跳转   │
               └──────────────────────────┘
          条件为真 │                 │ 条件为假
                   ▼                 ▼
   ┌────────────────────┐   ┌────────────────────┐
   │ then               │   │ else               │
   │ 算 Then，跳 ifcont │   │ 算 Else，跳 ifcont │
   └────────────────────┘   └────────────────────┘
                   │                 │
                   ▼                 ▼
               ┌──────────────────────────┐
               │ ifcont                   │
               │ phi：从哪来就取哪个值    │
               └──────────────────────────┘
```

两条路最后汇合到 ifcont。问题是：if 表达式的值，到底是 then 算出的那个，还是 else 算出的那个？这要到运行时才知道。SSA 里又不能「先给变量赋一个值、再改」，于是有了 **phi 节点**：

```llvm
%iftmp = phi double [ 1.000000e+00, %then ], [ %addtmp, %else ]
;                     └─ 如果是从 then 块跳过来的，取 1.0
;                                          └─ 如果是从 else 块跳过来的，取 %addtmp
```

phi 的意思是「看控制流从哪个块来，就取哪个值」。它必须放在基本块的最开头。

### 代码

```cpp
Value *IfExprAST::codegen() {
  Value *CondV = Cond->codegen();
  if (!CondV)
    return nullptr;

  // 条件是一个 double，和 0.0 比较得到 i1：非 0 即为真
  CondV = Builder->CreateFCmpONE(CondV, ConstantFP::get(*TheContext, APFloat(0.0)), "ifcond");

  // 当前在哪个函数里：取插入点所在的块，再取它的父容器
  Function *TheFunction = Builder->GetInsertBlock()->getParent();

  // 建三个块。then 直接加到函数末尾；else 和 ifcont 先不加，等用到时再加
  BasicBlock *ThenBB = BasicBlock::Create(*TheContext, "then", TheFunction);
  BasicBlock *ElseBB = BasicBlock::Create(*TheContext, "else");
  BasicBlock *MergeBB = BasicBlock::Create(*TheContext, "ifcont");

  // 在当前块末尾生成条件跳转：真去 then，假去 else
  Builder->CreateCondBr(CondV, ThenBB, ElseBB);

  // ── then 分支 ──
  Builder->SetInsertPoint(ThenBB);           // 光标移到 then 块
  Value *ThenV = Then->codegen();
  if (!ThenV)
    return nullptr;
  Builder->CreateBr(MergeBB);                // 无条件跳到 ifcont
  ThenBB = Builder->GetInsertBlock();        // ← 关键：见下文

  // ── else 分支 ──
  TheFunction->insert(TheFunction->end(), ElseBB);   // 现在才把 else 块加到函数里
  Builder->SetInsertPoint(ElseBB);
  Value *ElseV = Else->codegen();
  if (!ElseV)
    return nullptr;
  Builder->CreateBr(MergeBB);
  ElseBB = Builder->GetInsertBlock();

  // ── 汇合块 ──
  TheFunction->insert(TheFunction->end(), MergeBB);
  Builder->SetInsertPoint(MergeBB);
  PHINode *PN = Builder->CreatePHI(Type::getDoubleTy(*TheContext), 2, "iftmp");  // 2 = 预计有 2 个来源
  PN->addIncoming(ThenV, ThenBB);            // 从 then 来：取 ThenV
  PN->addIncoming(ElseV, ElseBB);            // 从 else 来：取 ElseV
  return PN;                                 // phi 的结果就是整个 if 表达式的值
}
```

### 要点和扩展

- **为什么要 `ThenBB = Builder->GetInsertBlock();`**：`Then->codegen()` 里面可能还有嵌套的 if，它会建自己的块、把光标移走。所以 then 分支结束时，光标未必还在最初的 then 块里。phi 要记录的是「真正跳到 ifcont 的那个块」，所以要重新取一次当前块。这就是第 3 章说的「控制流一复杂，管理光标就是主要工作」。
- **为什么 else 和 ifcont 晚一点才加到函数里**：只是为了让块在函数里的排列顺序和生成顺序一致，打印出来更好读。对正确性没有影响。
- **条件为什么用 `ONE`**：Kaleidoscope 的条件是 double，「不等于 0」即为真。`one` 是 ordered not-equal，和第 3 章讲的 `olt`/`ult` 是同一套规则：条件是 NaN 时，`one` 给出假，走 else。
- **你不用很在意 phi**：第 7 章会讲一种更简单的办法：用内存存变量，让 LLVM 的 mem2reg 自动生成 phi。大多数前端（包括 Clang）都是这么做的。

## 5.3 for 循环：语法、AST 和 parser

```
for i = 1, i < n, 1.0 in putchard(42)
    └──┬──┘  └─┬──┘  └┬┘     └─────┬─────┘
     初始值    条件    步长       循环体
```

意思是：循环变量 `i` 从 1 开始，每轮加 1.0，只要 `i < n` 就继续。步长可以省略，默认是 1.0。

### AST

```cpp
class ForExprAST : public ExprAST {
  std::string VarName;                              // 循环变量名，比如 "i"
  std::unique_ptr<ExprAST> Start, End, Step, Body;  // 初始值、条件、步长（可为空）、循环体
public:
  ForExprAST(const std::string &VarName, std::unique_ptr<ExprAST> Start,
             std::unique_ptr<ExprAST> End, std::unique_ptr<ExprAST> Step,
             std::unique_ptr<ExprAST> Body)
      : VarName(VarName), Start(std::move(Start)), End(std::move(End)),
        Step(std::move(Step)), Body(std::move(Body)) {}
  Value *codegen() override;
};
```

注意 `End` 的名字有点误导：它不是「终值」，而是**继续循环的条件**，一个任意表达式。

### parser

```cpp
/// forexpr ::= 'for' identifier '=' expr ',' expr (',' expr)? 'in' expression
static std::unique_ptr<ExprAST> ParseForExpr() {
  getNextToken();                              // 吃掉 for

  if (CurTok != tok_identifier)
    return LogError("expected identifier after for");
  std::string IdName = IdentifierStr;          // 循环变量名
  getNextToken();

  if (CurTok != '=')
    return LogError("expected '=' after for");
  getNextToken();                              // 吃掉 =

  auto Start = ParseExpression();              // 初始值
  if (!Start)
    return nullptr;
  if (CurTok != ',')
    return LogError("expected ',' after for start value");
  getNextToken();

  auto End = ParseExpression();                // 条件
  if (!End)
    return nullptr;

  std::unique_ptr<ExprAST> Step;               // 步长可选：只有后面还有逗号才解析
  if (CurTok == ',') {
    getNextToken();
    Step = ParseExpression();
    if (!Step)
      return nullptr;
  }

  if (CurTok != tok_in)
    return LogError("expected 'in' after for");
  getNextToken();                              // 吃掉 in

  auto Body = ParseExpression();               // 循环体
  if (!Body)
    return nullptr;

  return std::make_unique<ForExprAST>(IdName, std::move(Start), std::move(End),
                                      std::move(Step), std::move(Body));
}
```

语法注释里的 `(',' expr)?`，`?` 表示「可有可无」。代码里对应的就是那个 `if (CurTok == ',')`：偷看一个 token，是逗号才解析步长。`Step` 没解析时保持为空指针，codegen 时会检查它。

## 5.3 for 的 codegen：一个跳回自己的块

循环的关键是一条**回边**：loop 块末尾的条件跳转，可以跳回 loop 块自己的开头。

```
          ┌──────────────────────┐
          │ entry                │
          │ 算初始值，跳到 loop  │
          └──────────────────────┘
                     │
                     ▼
   ┌────────────────────────────────────────┐
   │ loop                                   │◄──┐
   │ i = phi [初始值, entry], [nextvar, loop]│   │ 条件为真：
   │ 执行循环体；nextvar = i + 步长          │   │ 再来一轮
   │ 算条件，条件跳转                        │───┘
   └────────────────────────────────────────┘
                     │ 条件为假
                     ▼
          ┌──────────────────────┐
          │ afterloop            │
          │ for 的值：0.0        │
          └──────────────────────┘
```

循环变量 `i` 用 phi 表示：第一次进入 loop 时（从 entry 来），`i` 是初始值；之后每次从回边跳回来（从 loop 自己来），`i` 是上一轮算出的 `nextvar`。SSA 里 `i` 不能被修改，但通过 phi，它在每一轮都有一个新的值。

### 代码

```cpp
Value *ForExprAST::codegen() {
  // 先算初始值（这时循环变量还不在作用域里）
  Value *StartVal = Start->codegen();
  if (!StartVal)
    return nullptr;

  Function *TheFunction = Builder->GetInsertBlock()->getParent();
  BasicBlock *PreheaderBB = Builder->GetInsertBlock();   // 记下循环前的块，给 phi 用
  BasicBlock *LoopBB = BasicBlock::Create(*TheContext, "loop", TheFunction);

  Builder->CreateBr(LoopBB);                 // 从当前块无条件跳进 loop
  Builder->SetInsertPoint(LoopBB);           // 光标移到 loop 块

  // phi 先只填一个来源：从 preheader 来时取初始值。另一个来源（回边）等会儿再补
  PHINode *Variable = Builder->CreatePHI(Type::getDoubleTy(*TheContext), 2, VarName);
  Variable->addIncoming(StartVal, PreheaderBB);

  // 把循环变量登记到符号表。如果外面有同名变量（比如同名的函数参数），先存起来
  Value *OldVal = NamedValues[VarName];
  NamedValues[VarName] = Variable;

  // 生成循环体。它的值不用，但出错要报
  if (!Body->codegen())
    return nullptr;

  // 步长：没写就用 1.0
  Value *StepVal = nullptr;
  if (Step) {
    StepVal = Step->codegen();
    if (!StepVal)
      return nullptr;
  } else {
    StepVal = ConstantFP::get(*TheContext, APFloat(1.0));
  }
  Value *NextVar = Builder->CreateFAdd(Variable, StepVal, "nextvar");   // 下一轮的 i

  // 算条件，和 0.0 比较得到 i1
  Value *EndCond = End->codegen();
  if (!EndCond)
    return nullptr;
  EndCond = Builder->CreateFCmpONE(EndCond, ConstantFP::get(*TheContext, APFloat(0.0)), "loopcond");

  BasicBlock *LoopEndBB = Builder->GetInsertBlock();   // 循环体可能建了新块，取当前块
  BasicBlock *AfterBB = BasicBlock::Create(*TheContext, "afterloop", TheFunction);

  Builder->CreateCondBr(EndCond, LoopBB, AfterBB);    // 真：跳回 loop（回边）；假：离开
  Builder->SetInsertPoint(AfterBB);                   // 之后的代码都写在 afterloop 里

  Variable->addIncoming(NextVar, LoopEndBB);          // 现在才补上 phi 的第二个来源

  // 恢复被循环变量「遮住」的外层同名变量
  if (OldVal)
    NamedValues[VarName] = OldVal;
  else
    NamedValues.erase(VarName);

  return Constant::getNullValue(Type::getDoubleTy(*TheContext));   // for 的值永远是 0.0
}
```

### 要点和扩展

- **phi 为什么分两次填**：建 phi 的时候，`nextvar` 还没生成，也不知道循环体最后会结束在哪个块。所以先填已知的那一个来源，等循环体和步长都生成完了再补另一个。
- **循环体先执行，再判断条件**：条件是在 loop 块末尾才检查的，所以循环体至少执行一次，就像 C 里的 `do { ... } while (...)`。而且条件里用的是**这一轮**的 `i`，不是 `nextvar`。所以 `printstar(10)` 会打印 10 个星号（i 从 1 到 10），而不是 9 个。这是教程的设计选择，和 C 的 `for` 不一样。
- **变量遮蔽（shadowing）**：`OldVal` 那几行就是「作用域栈」的最简单版本：进入循环时保存外层同名变量，离开时恢复。循环变量只在循环内部可见。
- **注意 `NamedValues[VarName]` 又会插入空条目**：外层没有同名变量时，这一句会插入一个空指针，下一句立刻覆盖。最后用 `erase` 清理掉，所以没有留下垃圾。

**对 payoff 脚本的启示**：遍历事件日期的循环，在 GPU 上有个好消息：同一个 warp 里的 32 个线程处理的是同一个合约、同样的事件日期，循环次数完全一致，不会产生分支分歧。而 if 就不一定了：障碍是否触发取决于每条路径的值，同一个 warp 里可能有的线程走 then、有的走 else，两个分支就要串行执行。下一节的运行结果里会看到，优化器能把简单的 if 变成不带分支的 `select`，这正是 GPU 上想要的。

## 实际运行结果

下面是用 `Chapter5/toy.cpp` 实际跑出的结果。为了看清楚 codegen 本来生成了什么，还编译了一个去掉四个优化 pass 的版本，给出优化前和优化后的 IR。

### 1. 斐波那契：`def fib(x) if x < 3 then 1 else fib(x-1)+fib(x-2);`

**优化前**（codegen 原样输出）：

```llvm
define double @fib(double %x) {
entry:
  %cmptmp = fcmp ult double %x, 3.000000e+00
  %booltmp = uitofp i1 %cmptmp to double            ; < 的结果转成 double
  %ifcond = fcmp one double %booltmp, 0.000000e+00  ; 又和 0 比较，转回 i1
  br i1 %ifcond, label %then, label %else
then:                                             ; preds = %entry
  br label %ifcont                                  ; then 分支的值是常量 1，没有指令
else:                                             ; preds = %entry
  %subtmp = fsub double %x, 1.000000e+00
  %calltmp = call double @fib(double %subtmp)
  %subtmp1 = fsub double %x, 2.000000e+00
  %calltmp2 = call double @fib(double %subtmp1)
  %addtmp = fadd double %calltmp, %calltmp2
  br label %ifcont
ifcont:                                           ; preds = %else, %then
  %iftmp = phi double [ 1.000000e+00, %then ], [ %addtmp, %else ]
  ret double %iftmp
}
```

**优化后**：

```llvm
define double @fib(double %x) {
entry:
  %cmptmp = fcmp ult double %x, 3.000000e+00
  br i1 %cmptmp, label %ifcont, label %else         ; 直接跳到 ifcont，then 块没了
else:                                             ; preds = %entry
  %subtmp = fadd double %x, -1.000000e+00
  %calltmp = call double @fib(double %subtmp)
  %subtmp1 = fadd double %x, -2.000000e+00
  %calltmp2 = call double @fib(double %subtmp1)
  %addtmp = fadd double %calltmp, %calltmp2
  br label %ifcont
ifcont:                                           ; preds = %entry, %else
  %iftmp = phi double [ %addtmp, %else ], [ 1.000000e+00, %entry ]
  ret double %iftmp
}
```

```
fib(10);  →  Evaluated to 55.000000
```

两处变化很有代表性：

- **`uitofp` 加 `fcmp one` 被去掉了**：「把 i1 转成 double，再和 0 比较转回 i1」等于什么都没做，InstCombine 把它们合并成了原来的 `%cmptmp`。这是前端「所有值都是 double」这个设计带来的多余转换，优化器帮忙清理掉了。
- **空的 then 块被删了**：then 块里只有一条跳转，SimplifyCFG 把它去掉，让 entry 直接跳到 ifcont，phi 的来源也相应改成了 `%entry`。第 4 章说「SimplifyCFG 第 5 章才有用」，指的就是这个。

### 2. for 循环：`def printstar(n) for i = 1, i < n, 1.0 in putchard(42);`

**优化后**：

```llvm
define double @printstar(double %n) {
entry:
  br label %loop
loop:                                             ; preds = %loop, %entry
  %i = phi double [ 1.000000e+00, %entry ], [ %nextvar, %loop ]
  %calltmp = call double @putchard(double 4.200000e+01)     ; 循环体：打印 '*'
  %nextvar = fadd double %i, 1.000000e+00
  %cmptmp = fcmp ult double %i, %n                          ; 条件用的是这一轮的 i
  br i1 %cmptmp, label %loop, label %afterloop              ; 回边
afterloop:                                        ; preds = %loop
  ret double 0.000000e+00
}
```

```
printstar(10);  →  **********Evaluated to 0.000000
```

打印了 10 个星号，印证了上一节说的「先执行循环体、再用这一轮的 i 判断」。优化前的版本只是多了和 fib 一样的 `uitofp` + `fcmp one`。

### 3. 简单的 if 变成了 select：`def baz(x) if x then 1 else 0;`

```llvm
define double @baz(double %x) {
entry:
  %ifcond = fcmp ueq double %x, 0.000000e+00
  %. = select i1 %ifcond, double 0.000000e+00, double 1.000000e+00
  ret double %.
}
```

两个分支都只是常量，SimplifyCFG 干脆把整个 if 改写成了一条 `select` 指令：「条件为真取第一个值，否则取第二个」，没有任何跳转。注意条件也改了：原来是「x 不等于 0 取 1」，现在是「x 等于 0（或是 NaN）取 0」，两者完全等价，`one` 取反正好是 `ueq`。

## 小结与练习

第 5 章做完，Kaleidoscope 已经是图灵完备的语言了：有条件、有循环、有递归。

### 一句话记住每个概念

- **条件跳转 `br i1 %c, label %a, label %b`**：CPU 里没有 if，只有「按条件跳到两个地方之一」。
- **phi**：在块的汇合处，按「从哪个块跳过来」选一个值；必须放在块的开头。
- **回边**：跳回之前的块，就是循环；循环变量用 phi 在「第一次进入」和「从回边回来」之间选择。
- **`GetInsertBlock()`**：子表达式的 codegen 可能移动光标，给 phi 登记来源前要重新取当前块。
- **select**：不带跳转的「二选一」，简单的 if 会被优化成它。

### 常见疑问

- **phi 为什么叫 phi**：来自 SSA 理论里的 φ 函数，取「phony」（虚构的）之意：它不对应任何真实的机器指令，后端生成机器码时会把它变成寄存器之间的拷贝。
- **if 里嵌套 if 会怎样**：内层 if 会建自己的 then/else/ifcont 块，结束时光标停在内层的 ifcont 里。外层的 `ThenBB = Builder->GetInsertBlock()` 取到的就是这个块，所以 phi 依然正确。
- **for 里的循环变量能不能在循环体里修改**：不能。本章的语言还没有赋值，循环变量的新值只能由步长产生。第 7 章加了赋值以后才行。

### 对 payoff 脚本的启示

控制流在 GPU 上有一个和 CPU 很不一样的代价模型：同一个 warp 的 32 个线程同时执行同一条指令，如果它们在一个条件跳转上走了不同的方向，两个分支就要先后执行。所以：

- **循环次数取决于合约、不取决于路径**的循环（大多数事件日期循环），在 GPU 上没有分歧的代价。
- **条件取决于路径值**的 if（障碍触发、提前终止）会产生分歧。分支很短时，尽量生成 `select` 而不是跳转；分支很长时，可以考虑用「掩码」的方式两边都算、最后再选。
- **「提前退出循环」要谨慎**：比如敲出后不再观测。CPU 上这是优化，GPU 上可能让同一个 warp 里的线程循环次数不同，先结束的线程只能空等。

### 动手练习

- [ ] 编译运行第 5 章代码，输入 `fib` 和 `printstar`，确认输出和上面一致。
- [ ] 注释掉四个 `addPass`，输入一个嵌套的 if，比如 `def f(x) if x < 1 then 0 else if x < 2 then 1 else 2;`，对照输出画出它的控制流图，确认外层 phi 的来源块是哪个。
- [ ] 用 VS Code 调试器在 `IfExprAST::codegen` 里 `ThenBB = Builder->GetInsertBlock();` 前后各打一个断点，用上面那个嵌套 if 观察 `ThenBB` 的变化。
- [ ] 把 for 改成「先判断、再执行」的语义（和 C 的 for 一样）。提示：需要在进入 loop 之前多一次条件判断。

## 在 Mac 上编译运行

和第 4 章完全一样，在 `Chapter5` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs core orcjit native) \
  -rdynamic -o toy
```
