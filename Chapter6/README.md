# LLVM Kaleidoscope 教程精读 · 第 6 章：用户自定义运算符

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」第 6 章标签页（2026-12-05）。运行结果来自本文件夹的 `toy.cpp`，在 LLVM 20 上编译。

## 第 6 章概览：运算符其实就是特殊名字的函数

第 6 章让用户可以在 Kaleidoscope 代码里**自己定义运算符**，包括二元运算符（还能指定优先级）和一元运算符：

```
def unary-(v) 0-v;                    ← 一元负号：-x
def binary> 10 (LHS RHS) RHS < LHS;   ← 二元大于号，优先级 10
def binary : 1 (x y) y;               ← 「顺序执行」运算符，优先级最低
```

核心想法很简单：**一个用户定义的运算符，就是一个名字特殊的普通函数**。`def binary> ...` 定义的是一个叫 `binary>` 的两参数函数；之后写 `a > b`，就是调用 `binary>(a, b)`。要做的只是三件事：

1. parser 要能解析这种特殊的函数原型；
2. 定义一个新的二元运算符时，把它的优先级登记进 `BinopPrecedence`，这样 parser 之后就认识它；
3. codegen 遇到不认识的运算符时，生成对应函数的调用。

第 2 章里「把优先级放进一张表」的设计，在这里派上了用场：优先级表是运行时可以修改的，所以用户定义运算符不需要改 parser 的代码。

讲解参考 [官方第 6 章](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl06.html)。代码来自 LLVM Project 的 Kaleidoscope 教程（Apache License 2.0 with LLVM Exceptions），中文注释是本笔记加的。

**对 payoff 脚本的启示**：这一章的功能本身（让脚本作者自定义运算符）你们多半用不到，定价脚本的语法应该稳定、可预测。但它展示的思路很有用：**语法糖可以在前端翻译成普通函数调用**，后面的 codegen、优化、JIT 都不用改。

## 6.2 用户自定义二元运算符

### lexer 和 PrototypeAST

lexer 只是多认识两个关键字 `binary` 和 `unary`（`tok_binary = -11`、`tok_unary = -12`）。主要变化在函数原型上：它要记住自己是不是运算符，以及优先级。

```cpp
class PrototypeAST {
  std::string Name;
  std::vector<std::string> Args;
  bool IsOperator;       // 新增：是不是运算符
  unsigned Precedence;   // 新增：二元运算符的优先级

public:
  PrototypeAST(const std::string &Name, std::vector<std::string> Args,
               bool IsOperator = false, unsigned Prec = 0)   // 默认参数：普通函数不用传这两个
      : Name(Name), Args(std::move(Args)), IsOperator(IsOperator), Precedence(Prec) {}

  Function *codegen();
  const std::string &getName() const { return Name; }

  bool isUnaryOp() const { return IsOperator && Args.size() == 1; }    // 一个参数的运算符
  bool isBinaryOp() const { return IsOperator && Args.size() == 2; }   // 两个参数的运算符

  char getOperatorName() const {        // 运算符符号 = 函数名的最后一个字符
    assert(isUnaryOp() || isBinaryOp());
    return Name[Name.size() - 1];       // "binary>" → '>'
  }

  unsigned getBinaryPrecedence() const { return Precedence; }
};
```

构造函数里 `bool IsOperator = false, unsigned Prec = 0` 是 C++ 的**默认参数**：调用时不传这两个，就用等号后面的值。所以以前只传名字和参数的代码（比如 `__anon_expr` 的原型）不用改。

### ParsePrototype：三种原型

```cpp
static std::unique_ptr<PrototypeAST> ParsePrototype() {
  std::string FnName;
  unsigned Kind = 0;               // 0 = 普通函数，1 = 一元运算符，2 = 二元运算符
  unsigned BinaryPrecedence = 30;  // 没写优先级时默认 30

  switch (CurTok) {
  default:
    return LogErrorP("Expected function name in prototype");
  case tok_identifier:             // 普通函数：foo(x y)
    FnName = IdentifierStr;
    Kind = 0;
    getNextToken();
    break;
  case tok_unary:                  // unary!(v)
    getNextToken();
    if (!isascii(CurTok))
      return LogErrorP("Expected unary operator");
    FnName = "unary";
    FnName += (char)CurTok;        // 函数名拼成 "unary!"
    Kind = 1;
    getNextToken();
    break;
  case tok_binary:                 // binary> 10 (LHS RHS)
    getNextToken();
    if (!isascii(CurTok))
      return LogErrorP("Expected binary operator");
    FnName = "binary";
    FnName += (char)CurTok;        // 函数名拼成 "binary>"
    Kind = 2;
    getNextToken();
    if (CurTok == tok_number) {    // 可选的优先级数字
      if (NumVal < 1 || NumVal > 100)
        return LogErrorP("Invalid precedence: must be 1..100");
      BinaryPrecedence = (unsigned)NumVal;
      getNextToken();
    }
    break;
  }

  ...   // 解析 '(' 参数名 ')'，和以前一样

  if (Kind && ArgNames.size() != Kind)     // 一元必须 1 个参数，二元必须 2 个
    return LogErrorP("Invalid number of operands for operator");

  return std::make_unique<PrototypeAST>(FnName, ArgNames, Kind != 0, BinaryPrecedence);
}
```

### codegen：不认识的运算符就去调函数

`BinaryExprAST::codegen` 的 switch 里，内置的 `+ - * <` 照旧生成指令。不在其中的，就当成用户定义的运算符：

```cpp
  default:
    break;          // 以前这里是报错，现在跳出 switch 继续往下
  }

  // 不是内置运算符，就一定是用户定义的：生成一个对 "binary" + Op 的调用
  Function *F = getFunction(std::string("binary") + Op);
  assert(F && "binary operator not found!");

  Value *Ops[] = {L, R};                          // 两个实参
  return Builder->CreateCall(F, Ops, "binop");
```

### 登记优先级

最后一步，在 `FunctionAST::codegen` 里：定义的是二元运算符时，把它的优先级放进表里；生成失败就再删掉。

```cpp
  // 如果是运算符，安装它
  if (P.isBinaryOp())
    BinopPrecedence[P.getOperatorName()] = P.getBinaryPrecedence();
  ...
  // 函数体生成失败
  TheFunction->eraseFromParent();
  if (P.isBinaryOp())
    BinopPrecedence.erase(P.getOperatorName());   // 撤销安装
```

### 要点和扩展

- **parser 和 codegen 交替进行**：优先级是在 codegen 时登记的，而下一句输入的解析会用到它。这在 Kaleidoscope 里没问题，因为它是「解析一条、生成一条」的交互式语言。如果先把整个文件解析完再统一 codegen，这个设计就不成立了。
- **注意里面的这个 `assert`**：如果用了一个没定义过的运算符，它不会报一个友好的错误，而是直接断言失败（release 版本里断言被去掉，就是空指针调用）。不过正常情况下走不到这里：没定义的运算符不在优先级表里，parser 根本不会把它当成二元运算符。
- **用户运算符是函数调用，不是指令**：`a > b` 会变成 `call @"binary>"(...)`，比内置的 `<` 多一次函数调用。本章的优化器没有内联 pass，所以这个开销会一直存在。

## 6.3 用户自定义一元运算符

二元运算符只是往优先级表里加一行，语法本身不变。一元运算符就不同了：第 2 章的 parser 根本不认识 `-x`、`!x` 这种写法，要加一个新的语法层。

### AST

```cpp
class UnaryExprAST : public ExprAST {
  char Opcode;                         // 运算符字符，比如 '-'、'!'
  std::unique_ptr<ExprAST> Operand;    // 唯一的操作数
public:
  UnaryExprAST(char Opcode, std::unique_ptr<ExprAST> Operand)
      : Opcode(Opcode), Operand(std::move(Operand)) {}
  Value *codegen() override;
};
```

### parser：在 primary 外面包一层 unary

```cpp
/// unary
///   ::= primary
///   ::= '!' unary
static std::unique_ptr<ExprAST> ParseUnary() {
  // 当前 token 不是运算符字符，就是一个普通的 primary
  if (!isascii(CurTok) || CurTok == '(' || CurTok == ',')
    return ParsePrimary();

  // 否则它就是一个一元运算符：记下来，再递归解析它的操作数
  int Opc = CurTok;
  getNextToken();
  if (auto Operand = ParseUnary())        // 递归：支持 !!x、-!x 这种嵌套
    return std::make_unique<UnaryExprAST>(Opc, std::move(Operand));
  return nullptr;
}
```

然后把 `ParseExpression` 和 `ParseBinOpRHS` 里所有调用 `ParsePrimary()` 的地方，都换成 `ParseUnary()`：

```cpp
/// expression ::= unary binoprhs
static std::unique_ptr<ExprAST> ParseExpression() {
  auto LHS = ParseUnary();       // 以前是 ParsePrimary()
  ...
}

// ParseBinOpRHS 里读右操作数的那一句同样换掉
    auto RHS = ParseUnary();     // 以前是 ParsePrimary()
```

这样语法的层次变成：**表达式 = 一元式，后面跟若干个 [二元运算符, 一元式]；一元式 = 若干个一元运算符 + primary**。一元运算符比任何二元运算符都结合得紧，`-a*b` 是 `(-a)*b`。

### codegen

```cpp
Value *UnaryExprAST::codegen() {
  Value *OperandV = Operand->codegen();
  if (!OperandV)
    return nullptr;

  // 和二元运算符一样：去找名字叫 "unary" + 运算符 的函数
  Function *F = getFunction(std::string("unary") + Opcode);
  if (!F)
    return LogErrorV("Unknown unary operator");

  return Builder->CreateCall(F, OperandV, "unop");
}
```

注意一元运算符**没有内置的**，连负号都没有。`-x` 要先 `def unary-(v) 0-v;` 才能用。

### 要点和扩展

- **`ParseUnary` 的判断条件**：`!isascii(CurTok)` 排除掉标识符、数字、关键字这些（它们的 token 是负数）；`(` 和 `,` 是 ASCII 字符，但它们不是运算符，要单独排除。剩下的任何 ASCII 字符，都当成一元运算符。
- **同一个字符可以既是一元又是二元**：`-` 就是例子。内置的二元 `-` 和用户定义的一元 `unary-` 互不冲突：在表达式开头或运算符后面出现，就是一元；在两个操作数中间出现，就是二元。这是由 parser 所处的位置决定的。

## 实际运行结果

下面的输出都是用 `Chapter6/toy.cpp` 实际跑出来的。

### 1. 定义一组运算符

官方教程用这一组定义，把「非、负、大于、或、与、等于、顺序执行」都用 Kaleidoscope 自己写了出来：

```
def unary!(v) if v then 0 else 1;
def unary-(v) 0-v;
def binary> 10 (LHS RHS) RHS < LHS;
def binary| 5 (LHS RHS) if LHS then 1 else if RHS then 1 else 0;
def binary& 6 (LHS RHS) if !LHS then 0 else !!RHS;
def binary = 9 (LHS RHS) !(LHS < RHS | LHS > RHS);
def binary : 1 (x y) y;
```

生成的函数名字很有意思。特殊字符不是合法的 IR 标识符，所以 LLVM 给它们加了引号：

```llvm
define double @"binary>"(double %LHS, double %RHS) {
entry:
  %cmptmp = fcmp ult double %RHS, %LHS            ; a > b 就是 b < a
  %booltmp = uitofp i1 %cmptmp to double
  ret double %booltmp
}

define double @"binary="(double %LHS, double %RHS) {
entry:
  %cmptmp = fcmp ult double %LHS, %RHS            ; 内置的 < 直接生成指令
  %booltmp = uitofp i1 %cmptmp to double
  %binop = call double @"binary>"(double %LHS, double %RHS)               ; 用户定义的 > 变成函数调用
  %binop1 = call double @"binary|"(double %booltmp, double %binop)        ; | 也是
  %unop = call double @"unary!"(double %binop1)                           ; 一元 ! 也是
  ret double %unop
}
```

`binary=` 的定义 `!(LHS < RHS | LHS > RHS)` 里，内置的 `<` 生成了 `fcmp` 指令，而用户定义的 `>`、`|`、`!` 都变成了 `call`。这正是上一节说的「用户运算符就是函数调用」。

试用一下：

| 输入 | 输出 |
| --- | --- |
| `-(3+4);` | `Evaluated to -7.000000` |
| `5 > 3;` | `Evaluated to 1.000000` |
| `2 = 2;` | `Evaluated to 1.000000` |

### 2. 顺序运算符 `:`

`def binary : 1 (x y) y;` 定义了一个优先级最低的运算符，它忽略左边、返回右边。但因为两边都会被求值（先左后右），它的实际效果是「按顺序做几件事」：

```
extern printd(x);
printd(123) : printd(456) : printd(789);
```

```
123.000000
456.000000
789.000000
Evaluated to 0.000000
```

这就是「用一个自定义运算符充当块」。它也印证了「求值顺序由 codegen 决定」：`BinaryExprAST::codegen` 先生成左边、再生成右边，所以打印顺序是 123、456、789。

### 3. Mandelbrot 集

官方教程用上面这些运算符写了一个完整的小程序，在终端里用字符画出 Mandelbrot 集（前面还需要先定义 `unary-`、`binary>`、`binary|`、`binary:`）：

```
extern putchard(char);
def printdensity(d)
  if d > 8 then putchard(32)            # ' '
  else if d > 4 then putchard(46)       # '.'
  else if d > 2 then putchard(43)       # '+'
  else putchard(42);                    # '*'

def mandelconverger(real imag iters creal cimag)
  if iters > 255 | (real*real + imag*imag > 4) then iters
  else mandelconverger(real*real - imag*imag + creal, 2*real*imag + cimag,
                       iters+1, creal, cimag);

def mandelconverge(real imag) mandelconverger(real, imag, 0, real, imag);

def mandelhelp(xmin xmax xstep ymin ymax ystep)
  for y = ymin, y < ymax, ystep in (
    (for x = xmin, x < xmax, xstep in printdensity(mandelconverge(x, y)))
    : putchard(10));

def mandel(realstart imagstart realmag imagmag)
  mandelhelp(realstart, realstart+realmag*78, realmag,
             imagstart, imagstart+imagmag*40, imagmag);

mandel(-2.3, -1.3, 0.05, 0.07);
```

实际输出：

```
*******************************************************************************
*******************************************************************************
****************************************++++++*********************************
************************************+++++...++++++*****************************
*********************************++++++++.. ...+++++***************************
*******************************++++++++++..   ..+++++**************************
******************************++++++++++.     ..++++++*************************
****************************+++++++++....      ..++++++************************
**************************++++++++.......      .....++++***********************
*************************++++++++.   .            ... .++**********************
***********************++++++++...                     ++**********************
*********************+++++++++....                    .+++*********************
******************+++..+++++....                      ..+++********************
**************++++++. ..........                        +++********************
***********++++++++..        ..                         .++********************
*********++++++++++...                                 .++++*******************
********++++++++++..                                   .++++*******************
*******++++++.....                                    ..++++*******************
*******+........                                     ...++++*******************
*******+... ....                                     ...++++*******************
*******+++++......                                    ..++++*******************
*******++++++++++...                                   .++++*******************
*********++++++++++...                                  ++++*******************
**********+++++++++..        ..                        ..++********************
*************++++++.. ..........                        +++********************
******************+++...+++.....                      ..+++********************
*********************+++++++++....                    ..++*********************
***********************++++++++...                     +++*********************
*************************+++++++..   .            ... .++**********************
**************************++++++++.......      ......+++***********************
****************************+++++++++....      ..++++++************************
*****************************++++++++++..     ..++++++*************************
*******************************++++++++++..  ...+++++**************************
*********************************++++++++.. ...+++++***************************
***********************************++++++....+++++*****************************
***************************************++++++++********************************
*******************************************************************************
*******************************************************************************
*******************************************************************************
*******************************************************************************
*******************************************************************************
```

有一个小坑可以留意：如果没有先定义 `unary-`，最后一句 `mandel(-2.3, ...)` 会报 `Unknown unary operator`。因为 `-2.3` 里的负号不是数字的一部分（lexer 只认 `2.3`），而是一元运算符，必须有人定义过它。

## 小结与练习

第 6 章用不到一百行改动，让语言本身变得可扩展。它的技术点都在前端，LLVM 部分几乎没有新东西。

### 一句话记住每个概念

- **用户运算符 = 名字特殊的函数**：`a > b` 就是 `binary>(a, b)`，`-x` 就是 `unary-(x)`。
- **优先级表在运行时可改**：定义二元运算符时登记进 `BinopPrecedence`，parser 立刻就认识它。
- **unary 层**：在 primary 和二元表达式之间加一层，一元运算符比二元结合得紧。
- **`:` 运算符**：用「先左后右求值」的规则，模拟出「按顺序执行」的块。

### 常见疑问

- **能不能定义多个字符的运算符，比如 `>=`**：不能。lexer 把每个符号字符单独作为一个 token 返回，优先级表的键也是 `char`。要支持多字符运算符，得改 lexer 和表的结构。
- **用户定义的运算符会不会被内联**：本章不会，四个优化 pass 里没有内联。而且每个函数在独立的模块里，优化器也看不到别的模块里的函数体。
- **能不能重新定义内置的 `+`**：可以定义 `binary+` 这个函数，但它不会生效。`BinaryExprAST::codegen` 的 switch 先匹配内置的 `+`，根本走不到调用用户函数的那一步。

### 对 payoff 脚本的启示

这一章对你们最有用的是一个反向的结论：**哪些东西应该做成「内置」的**。Kaleidoscope 里只有 `+ - * <` 是内置的，生成一条指令；其他运算符都是函数调用。对定价脚本来说，`max`、`min`、比较、`and`/`or`、`exp`、`log` 这些高频操作，应该在 codegen 里直接翻译成 IR 指令或 LLVM intrinsic，而不是用脚本自己定义的函数。这样优化器才能看懂它们，GPU 后端也能生成最优的指令。

### 动手练习

- [ ] 编译运行第 6 章代码，把上面的运算符定义和 Mandelbrot 程序跑一遍。可以试着改 `mandel` 的参数，放大看局部。
- [ ] 定义 `def binary ^ 50 (x y) ...`，用 for 循环实现整数次幂。它的优先级比 `*`（40）高，验证 `2*3^2` 等于 18。
- [ ] 按第 2 章说的办法，把 `^` 改成右结合。提示：可以给 `PrototypeAST` 加一个结合性字段，或者先只对 `^` 特殊处理 `ParseBinOpRHS` 里递归传的值。
- [ ] 试着在没有定义 `binary>` 的情况下输入 `5 > 3;`，看 parser 报什么错，想一想为什么。

## 在 Mac 上编译运行

和第 4、5 章一样，在 `Chapter6` 文件夹里：

```bash
LLVM=$(brew --prefix llvm)
$LLVM/bin/clang++ -g -O3 toy.cpp \
  $($LLVM/bin/llvm-config --cxxflags --ldflags --system-libs --libs core orcjit native) \
  -rdynamic -o toy
```
