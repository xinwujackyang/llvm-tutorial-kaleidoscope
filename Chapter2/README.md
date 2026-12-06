# LLVM Kaleidoscope 教程精读 · 第 2 章

> 同步自 Claude Doc「LLVM Kaleidoscope 教程精读」（2026-12-05）。文档里的图在这里换成了文字版。

## 阅读说明

这份笔记逐章精读 LLVM 官方教程《My First Language Frontend with LLVM》（Kaleidoscope），每章包括三部分：原文要点的中文讲解、扩展背景、代码逐段注释。目前写到第 2 章，后续章节会接着补进来。

- **怎么用**：建议和原文并排看。先读这里的讲解弄清思路，再对照原文代码自己敲一遍。
- **版本**：代码以官方网页当前版本为准。如果你本机的 Homebrew LLVM 版本较旧，个别 API 可能对不上，以本机版本对应 release 分支下 `llvm/examples/Kaleidoscope/` 里的代码为准。
- **和我们项目的关系**：每章末尾有一节「对 payoff 脚本的启示」，说明这一章的技术在把 MC 引擎的 payoff 脚本编译到 GPU 时对应哪一环。
- **版权说明**：文中引用的代码来自 LLVM Project 的 Kaleidoscope 教程，按 Apache License 2.0 with LLVM Exceptions 授权；代码里的中文注释是本笔记加的。原文：[Chapter 2](https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl02.html)。

## 第 2 章概览：把 token 流变成一棵树

第 2 章在第 1 章的 lexer 之上写出 parser，把一串 token 组装成 AST（抽象语法树）。这一章还完全不涉及 LLVM，做完后的程序只能判断输入是否合乎语法，并报告错误。

在整个编译器里，这一章所处的位置是：

1. **Lexer（第 1 章）**：字符流 → token 流。`def foo(x) x+1` 变成 `tok_def`、`tok_identifier(foo)`、`(`、……
2. **Parser（本章）**：token 流 → AST。弄清楚谁是谁的操作数、谁是函数名、谁是参数。
3. **Codegen（第 3 章）**：AST → LLVM IR。
4. **优化与 JIT（第 4 章起）**：LLVM IR → 机器码并执行。

本章用到两种解析技术：

- **递归下降（Recursive Descent）**：每条语法规则写成一个函数，函数之间互相调用。用于数字、括号、标识符、函数原型等大部分结构。
- **运算符优先级解析（Operator-Precedence Parsing）**：专门处理 `a+b*c` 这类二元表达式，靠一张优先级表决定谁先结合。

**扩展：为什么需要 AST，而不是边读边算？** 第 1 章的 lexer 只知道「这里有个 `+`」，但不知道 `+` 的左右两边是什么。AST 把这种结构关系显式地存下来，后面的阶段（解释执行、类型检查、生成 IR）都只需要遍历这棵树，不用再关心原始文本里的空格、括号、优先级。你们 MC 引擎的 payoff 脚本现在就是解释 AST，所以这一章讲的正是你们已有系统的前半段。

## 2.2 AST：每种语法结构一个类

Kaleidoscope 的 AST 只有 7 个类：4 种表达式节点，加上函数原型、函数定义两种顶层结构，再加一个公共基类。原则是**语言里每种结构对应一种节点**，节点里只存后续阶段需要的信息。

| 类 | 表示什么 | 存了什么 | 例子 |
| --- | --- | --- | --- |
| `ExprAST` | 所有表达式的基类 | 无 | — |
| `NumberExprAST` | 数字字面量 | `double Val` | `1.0` |
| `VariableExprAST` | 变量引用 | `std::string Name` | `x` |
| `BinaryExprAST` | 二元运算 | 运算符 `Op` + 左右子树 | `x+y` |
| `CallExprAST` | 函数调用 | 函数名 + 参数列表 | `foo(x, 1)` |
| `PrototypeAST` | 函数签名 | 函数名 + 参数名列表 | `foo(x y)` |
| `FunctionAST` | 函数定义 | 原型 + 函数体表达式 | `def foo(x y) x+y` |

### 表达式节点

```cpp
namespace {   // 匿名命名空间：这些类只在本文件内可见，避免和别的文件重名

/// 所有表达式节点的基类
class ExprAST {
public:
  // 虚析构函数：通过基类指针 delete 子类对象时，保证调用的是子类的析构函数。
  // 这里 unique_ptr<ExprAST> 实际指向各种子类，没有它会内存泄漏/未定义行为。
  virtual ~ExprAST() = default;
  // 第 3 章会在这里加一个 virtual codegen()，每个子类各自实现
};

/// 数字字面量，如 "1.0"
class NumberExprAST : public ExprAST {
  double Val;              // Kaleidoscope 只有 double 一种类型
public:
  NumberExprAST(double Val) : Val(Val) {}   // 初始化列表：把参数 Val 存进成员 Val
};

/// 变量引用，如 "a"
class VariableExprAST : public ExprAST {
  std::string Name;        // 只存名字；名字指向哪个值，要到 codegen 时才查
public:
  VariableExprAST(const std::string &Name) : Name(Name) {}
};

/// 二元运算，如 "a+b"
class BinaryExprAST : public ExprAST {
  char Op;                                // 运算符，'+'、'-'、'*'、'<'
  std::unique_ptr<ExprAST> LHS, RHS;      // 左右操作数，本身也是任意表达式（子树）
public:
  BinaryExprAST(char Op, std::unique_ptr<ExprAST> LHS,
                std::unique_ptr<ExprAST> RHS)
      // std::move：把子树的所有权从参数「转交」给成员，不发生拷贝
      : Op(Op), LHS(std::move(LHS)), RHS(std::move(RHS)) {}
};

/// 函数调用，如 "foo(a, b+1)"
class CallExprAST : public ExprAST {
  std::string Callee;                          // 被调函数名
  std::vector<std::unique_ptr<ExprAST>> Args;  // 每个实参都是一棵表达式子树
public:
  CallExprAST(const std::string &Callee,
              std::vector<std::unique_ptr<ExprAST>> Args)
      : Callee(Callee), Args(std::move(Args)) {}
};
```

### 函数原型和函数定义

```cpp
/// 函数原型：名字 + 参数名（参数个数由此隐含确定）
/// 注意它不继承 ExprAST：原型不是表达式，不能出现在 'x+...' 这种位置
class PrototypeAST {
  std::string Name;
  std::vector<std::string> Args;   // 只有参数名，没有类型：所有参数都是 double
public:
  PrototypeAST(const std::string &Name, std::vector<std::string> Args)
      : Name(Name), Args(std::move(Args)) {}
  const std::string &getName() const { return Name; }
};

/// 函数定义：原型 + 函数体
class FunctionAST {
  std::unique_ptr<PrototypeAST> Proto;
  std::unique_ptr<ExprAST> Body;   // 函数体就是一个表达式，它的值即返回值
public:
  FunctionAST(std::unique_ptr<PrototypeAST> Proto,
              std::unique_ptr<ExprAST> Body)
      : Proto(std::move(Proto)), Body(std::move(Body)) {}
};

} // end anonymous namespace
```

### 要点和扩展

- **AST 里没有括号和优先级**。`(a+b)*c` 解析完后只剩树的形状：`*` 是根，左子树是 `a+b`。括号的作用在解析时就已经体现在树结构里了，所以不需要 `ParenExprAST`。
- **没有类型信息**：所有值都是 double，所以节点里不存类型。真实语言（包括你们的 payoff 脚本）通常要加一个类型字段，或者单独做一遍类型检查。
- **unique_ptr 表达了「树」的所有权**：每个子节点只有一个父节点拥有它，父节点析构时子树自动释放。`std::move` 的意思是「我把这个指针交出去，自己不再持有」。move 之后原变量变为空，不能再用。
- **还不是图灵完备的**：没有 if 和循环。这两样在第 5 章加入。

**对 payoff 脚本的启示**：可以对照你们现有的 AST 定义列一张类似的表：有哪些节点类型、每个存了什么。比如事件日期、路径观测值、`max`/`min` 这类内建函数、状态变量的赋值，各自对应什么节点。第 3 章写 codegen 时，基本就是给这张表里每一行写一个 `codegen()`。

## 2.3 Parser 基础：一个 token 的前瞻和错误返回约定

parser 始终只往前看一个 token（存在 `CurTok` 里），所有解析函数都靠它决定下一步走哪条路。出错时统一返回 `nullptr`，调用者检查到空指针就逐层向上返回。

```cpp
/// CurTok：parser 当前正在看的 token（前瞻 token）
/// getNextToken：从 lexer 再读一个 token，存进 CurTok，并把它返回
static int CurTok;
static int getNextToken() { return CurTok = gettok(); }
// 赋值表达式的值就是被赋的值，所以这一行既更新了 CurTok 又返回了它
// （和第 1 章 isalnum((LastChar = getchar())) 是同一个写法）

/// LogError*：错误处理的小工具
std::unique_ptr<ExprAST> LogError(const char *Str) {
  fprintf(stderr, "Error: %s\n", Str);   // 打印到标准错误输出
  return nullptr;                         // 空指针 = 「解析失败」
}
// 和上面一样，只是返回类型不同，给解析原型的函数用
std::unique_ptr<PrototypeAST> LogErrorP(const char *Str) {
  LogError(Str);
  return nullptr;
}
```

### 要点和扩展

- **一个关键约定**：每个 `ParseXxx()` 函数被调用时，`CurTok` 正好是它要解析的结构的**第一个 token**；返回时，它已经把属于自己的 token 全部「吃掉」，`CurTok` 停在**紧跟其后的下一个 token** 上。读后面每个函数时，都可以用这条约定检查它对不对。这和第 1 章 lexer 里 `LastChar` 总是「多读一个」是同一个思路。
- **为什么 LogError 有两个版本**：C++ 函数的返回类型要匹配。`ParseNumberExpr` 返回 `unique_ptr<ExprAST>`，`ParsePrototype` 返回 `unique_ptr<PrototypeAST>`，所以需要两个版本，好让各自能直接写 `return LogError(...)`。
- **错误处理很简陋**：遇到第一个错误就打印并放弃当前这一条顶层语句（第 2.7 节会看到怎么跳过）。生产级的 parser 通常要记录错误位置（行号、列号）、一次报告多个错误。你们的 payoff 脚本如果要给交易员或 quant 写，错误信息里带上行号会省很多排查时间。

## 2.4 基本表达式解析：一条语法规则一个函数

这一节是递归下降的典型写法：每条语法规则写成一个函数，函数名和注释里的规则一一对应。`ParsePrimary` 看一眼 `CurTok`，分派给对应的函数。

先说注释里的语法记号（类 BNF）：`::=` 读作「定义为」，`|` 或换行的另一条 `::=` 表示「或」，`*` 表示「重复零次或多次」，加引号的是字面字符。比如 `parenexpr ::= '(' expression ')'` 就是「括号表达式 = 左括号 + 一个表达式 + 右括号」。

### 数字

```cpp
/// numberexpr ::= number
static std::unique_ptr<ExprAST> ParseNumberExpr() {
  // 进来时 CurTok == tok_number，数值已由 lexer 存在全局变量 NumVal 里
  auto Result = std::make_unique<NumberExprAST>(NumVal);
  getNextToken();            // 吃掉这个数字，CurTok 前进到下一个 token（遵守 2.3 的约定）
  return std::move(Result);
}
```

### 括号

```cpp
/// parenexpr ::= '(' expression ')'
static std::unique_ptr<ExprAST> ParseParenExpr() {
  getNextToken();            // 吃掉 '('
  auto V = ParseExpression();   // 括号里可以是任意表达式 → 递归调用
  if (!V)
    return nullptr;          // 里面解析失败，错误已经打印过，直接往上传

  if (CurTok != ')')
    return LogError("expected ')'");
  getNextToken();            // 吃掉 ')'
  return V;                  // 注意：返回的是括号里的表达式本身，没有新建「括号节点」
}
```

`ParseParenExpr` 调用 `ParseExpression`，而 `ParseExpression` 又可能（经 `ParsePrimary`）调回 `ParseParenExpr`。这就是「递归下降」里「递归」的来源：嵌套的括号 `((1+2))` 对应嵌套的函数调用。

### 标识符：变量还是函数调用

```cpp
/// identifierexpr
///   ::= identifier                       变量引用
///   ::= identifier '(' expression* ')'   函数调用
static std::unique_ptr<ExprAST> ParseIdentifierExpr() {
  std::string IdName = IdentifierStr;   // 先把名字存下来：下一次 getNextToken 会覆盖 IdentifierStr

  getNextToken();            // 吃掉标识符

  if (CurTok != '(')         // 后面不是 '(' → 普通变量
    return std::make_unique<VariableExprAST>(IdName);

  // 后面是 '(' → 函数调用
  getNextToken();            // 吃掉 '('
  std::vector<std::unique_ptr<ExprAST>> Args;
  if (CurTok != ')') {       // 不是空参数列表 foo()
    while (true) {
      if (auto Arg = ParseExpression())   // 每个实参都是一个完整表达式
        Args.push_back(std::move(Arg));
      else
        return nullptr;

      if (CurTok == ')')     // 参数列表结束
        break;

      if (CurTok != ',')     // 两个参数之间必须是逗号
        return LogError("Expected ')' or ',' in argument list");
      getNextToken();        // 吃掉 ','
    }
  }

  getNextToken();            // 吃掉 ')'

  return std::make_unique<CallExprAST>(IdName, std::move(Args));
}
```

这里用到了「前瞻」：光看到 `foo` 还不知道它是变量还是函数调用，要多看一个 token，是 `(` 才是调用。这正是 `CurTok` 作为一个 token 前瞻的用处。

### 分派器

```cpp
/// primary
///   ::= identifierexpr
///   ::= numberexpr
///   ::= parenexpr
static std::unique_ptr<ExprAST> ParsePrimary() {
  switch (CurTok) {          // 只看第一个 token 就能决定是哪种结构
  default:
    return LogError("unknown token when expecting an expression");
  case tok_identifier:
    return ParseIdentifierExpr();
  case tok_number:
    return ParseNumberExpr();
  case '(':                  // 单字符 token 直接用字符本身比较（lexer 返回的是它的 ASCII 码）
    return ParseParenExpr();
  }
}
```

### 要点和扩展

- **「primary」是什么**：不含二元运算符的最小表达式单元，比如数字、变量、函数调用、括号括起来的整体。二元表达式就是用运算符把若干个 primary 串起来，这是下一节的内容。
- **为什么只看一个 token 就够**：这门语言设计成每种结构的第一个 token 都不同（数字、标识符、左括号）。这种文法叫 LL(1)，递归下降处理起来最简单。设计你们自己的语法时也值得保持这个性质。
- **前置声明**：`ParseParenExpr` 要调用 `ParseExpression`，但后者定义在后面，所以代码前面有一行 `static std::unique_ptr<ExprAST> ParseExpression();` 先声明它。

**对 payoff 脚本的启示**：如果你们脚本里有 `max(S - K, 0)` 这种内建函数，在 parser 层面它和 `foo(a, b)` 完全一样，都是 `CallExprAST`。区别只在 codegen：遇到 `max` 不去调用一个外部函数，而是直接生成比较加 select 指令。

## 2.5 二元表达式：用优先级决定谁先结合

这是本章最难也最核心的一节。`x+y*z` 既可以理解成 `(x+y)*z`，也可以理解成 `x+(y*z)`；按数学惯例应该是后者。教程用**运算符优先级解析**解决这个问题：给每个运算符一个整数优先级，数字越大结合得越紧。

### 优先级表

```cpp
/// 每个二元运算符 → 优先级
static std::map<char, int> BinopPrecedence;

// 在 main() 里填表：
BinopPrecedence['<'] = 10;   // 最松
BinopPrecedence['+'] = 20;
BinopPrecedence['-'] = 20;
BinopPrecedence['*'] = 40;   // 最紧

/// 取当前 token 的优先级；不是二元运算符就返回 -1
static int GetTokPrecedence() {
  if (!isascii(CurTok))      // tok_identifier 等是负数，不是 ASCII 字符，肯定不是运算符
    return -1;

  // 查表。注意 std::map 的 operator[] 在查不到时会插入一个值为 0 的新条目，
  // 所以查 ')' 会得到 0（并把 ')' 写进表里）。这是个无害但不太干净的写法，
  // 更严谨的做法是用 find()。
  int TokPrec = BinopPrecedence[CurTok];
  if (TokPrec <= 0)          // 0 = 不在表里 = 不是二元运算符
    return -1;
  return TokPrec;
}
```

返回 -1 是一个巧妙的设计：所有非运算符（`)`、`;`、EOF、标识符……）的优先级都比任何真运算符低，所以下面的循环遇到它们时会自然停下，不需要单独判断「表达式是不是结束了」。

### 核心思路

一个二元表达式可以看成：**一个 primary，后面跟着若干个 [运算符, primary] 对**。

`a+b+(c+d)*e*f+g` = `a` 后跟 `[+, b]` `[+, (c+d)]` `[*, e]` `[*, f]` `[+, g]`。

问题就变成：从左到右处理这些对时，每个 primary 应该跟它左边的运算符结合，还是先跟右边更紧的运算符结合？

```cpp
/// expression ::= primary binoprhs
static std::unique_ptr<ExprAST> ParseExpression() {
  auto LHS = ParsePrimary();          // 先读第一个 primary
  if (!LHS)
    return nullptr;
  return ParseBinOpRHS(0, std::move(LHS));   // 再处理后面所有 [运算符, primary] 对
  // 传 0：任何真运算符（优先级 ≥ 10）都可以被吃掉
}

/// binoprhs ::= ('+' primary)*
/// ExprPrec：本次调用「允许吃掉」的最低优先级
/// LHS：已经解析好的左边部分
static std::unique_ptr<ExprAST> ParseBinOpRHS(int ExprPrec,
                                              std::unique_ptr<ExprAST> LHS) {
  while (true) {
    int TokPrec = GetTokPrecedence();

    // ① 当前运算符不够紧（或根本不是运算符，-1）：不归我管，把已有的 LHS 交回去
    if (TokPrec < ExprPrec)
      return LHS;

    // ② 确定是要处理的运算符，记下来并吃掉
    int BinOp = CurTok;
    getNextToken();

    // ③ 读运算符右边的 primary
    auto RHS = ParsePrimary();
    if (!RHS)
      return nullptr;

    // ④ 关键一步：偷看 RHS 后面的运算符。
    //    如果它比 BinOp 更紧，说明 RHS 应该先和后面结合，
    //    于是递归：以 RHS 为左边，把「比 BinOp 更紧」的那一串先吃完，结果作为新的 RHS。
    int NextPrec = GetTokPrecedence();
    if (TokPrec < NextPrec) {
      RHS = ParseBinOpRHS(TokPrec + 1, std::move(RHS));   // 为什么 +1 见下文
      if (!RHS)
        return nullptr;
    }

    // ⑤ 合并：LHS BinOp RHS 变成一个新节点，它就是新的 LHS，继续循环
    LHS = std::make_unique<BinaryExprAST>(BinOp, std::move(LHS), std::move(RHS));
  }
}
```

### 先用简单例子走一遍：`a+b*c`

1. `ParseExpression`：读到 primary `a`，调 `ParseBinOpRHS(0, a)`。
2. 当前 `+`，优先级 20 ≥ 0，吃掉；读 RHS = `b`。
3. 偷看下一个：`*` 是 40，比 20 紧 → 递归 `ParseBinOpRHS(21, b)`：
    1. 当前 `*`，40 ≥ 21，吃掉；读 RHS = `c`。
    2. 偷看：后面没有运算符了（-1），不递归。合并成 `b*c`。
    3. 下一轮：当前是 -1 < 21，返回 `b*c`。
4. RHS 变成 `b*c`，合并成 `a+(b*c)`。
5. 下一轮：-1 < 0，返回。结果正确。

### 为什么递归时传 `TokPrec + 1`

它保证了**同优先级运算符左结合**。以 `a+b*c+d` 为例：内层递归 `ParseBinOpRHS(21, b)` 吃掉 `*c` 后，遇到第二个 `+`（优先级 20 < 21），就停下来返回 `b*c`。这个 `+` 由外层循环处理，得到 `(a+(b*c))+d`，正是左结合。

如果传的是 `TokPrec` 而不加 1，内层会把优先级同为 20 的 `+d` 也吃进去，得到 `a+((b*c)+d)`。加法下结果相同，但 `a-b*c-d` 就会算错。

### 官方例子：`a+b+(c+d)*e*f+g`

| 步 | 所在层 | 当前运算符 | 读到的 RHS | 偷看下一个 | 动作 | LHS 变成 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 外层 (0) | `+` 20 | `b` | `+` 20，不更紧 | 直接合并 | `a+b` |
| 2 | 外层 (0) | `+` 20 | `(c+d)` | `*` 40，更紧 | 递归 (21) | — |
| 3 | 内层 (21) | `*` 40 | `e` | `*` 40，不更紧 | 直接合并 | `(c+d)*e` |
| 4 | 内层 (21) | `*` 40 | `f` | `+` 20，不更紧 | 直接合并 | `(c+d)*e*f` |
| 5 | 内层 (21) | `+` 20 < 21 | — | — | 返回给外层 | — |
| 6 | 外层 (0) | — | — | — | 合并第 2 步 | `(a+b)+((c+d)*e*f)` |
| 7 | 外层 (0) | `+` 20 | `g` | 无（-1） | 直接合并 | `…+g` |
| 8 | 外层 (0) | 无 -1 < 0 | — | — | 返回 | — |

括号 `(c+d)` 在第 2 步被当作一个 primary 整体读入（内部由 `ParseParenExpr` 递归解析），所以外面的优先级逻辑看不到括号里的 `+`。最终得到的树见下图。

```
最终的 AST：(c+d)*e*f 作为一个整体，成为第二个 + 的右子树

                 +            ← 第 7 步：…+g
               /   \
             +       g        ← 第 6 步
           /   \
         +       *            ← 第 1 步 (a+b) / 第 4 步 (*f)
        / \     / \
       a   b   *   f          ← 第 3 步 (*e)
              / \
             +   e            ← 括号内 (c+d)
            / \
           c   d
```

越靠下的节点越先计算：先算 c+d，再乘 e、乘 f，然后和 a+b 相加，最后加 g。

### 要点和扩展

- **和教科书写法的对比**：教科书常见的做法是每个优先级写一个函数（`ParseAdd` 调 `ParseMul`，`ParseMul` 调 `ParsePrimary`）。优先级一多，函数就很多。教程的写法把优先级放进一张表，只用一个函数，加新运算符只需要往表里加一行（第 6 章就是利用这一点支持用户自定义运算符）。这种算法在文献里也叫 precedence climbing。
- **没有右结合和一元运算符**：`-x` 现在解析不了（第 6 章加）；幂运算 `a^b^c` 通常要求右结合，要用时可以在递归时传 `TokPrec`（不加 1）来实现。

**对 payoff 脚本的启示**：如果你们的脚本支持 `and`/`or`、比较、加减乘除、幂运算，可以检查现有 parser 里的优先级和结合性是否和用户预期一致。这类 bug 在价格上会表现为「偏差不大但就是对不上」，很难查。

## 2.6 其余部分：函数原型、定义、extern 和顶层表达式

表达式能解析之后，剩下的就是把它们装进「函数」这个外壳里。这一节的四个函数都很短，套路和 2.4 一样。

### 函数原型

```cpp
/// prototype ::= id '(' id* ')'
/// 例如 foo(x y)。注意参数之间用空格分隔，不是逗号（教程有意简化）
static std::unique_ptr<PrototypeAST> ParsePrototype() {
  if (CurTok != tok_identifier)
    return LogErrorP("Expected function name in prototype");

  std::string FnName = IdentifierStr;   // 记下函数名
  getNextToken();                       // 吃掉函数名

  if (CurTok != '(')
    return LogErrorP("Expected '(' in prototype");

  std::vector<std::string> ArgNames;
  // 先 getNextToken()（第一次进来时吃掉的是 '('），只要读到的是标识符，就当参数名收下
  while (getNextToken() == tok_identifier)
    ArgNames.push_back(IdentifierStr);
  // 循环停下时，CurTok 应该正好是 ')'
  if (CurTok != ')')
    return LogErrorP("Expected ')' in prototype");

  getNextToken();                       // 吃掉 ')'

  return std::make_unique<PrototypeAST>(FnName, std::move(ArgNames));
}
```

`while (getNextToken() == tok_identifier)` 又是「先读、再判断」的写法：每次判断前都会调用一次 `getNextToken()`，读到不是标识符为止。和第 1 章的 `while (isalnum((LastChar = getchar())))` 一模一样，只是这次读的是 token 而不是字符。

### 函数定义

```cpp
/// definition ::= 'def' prototype expression
static std::unique_ptr<FunctionAST> ParseDefinition() {
  getNextToken();                       // 吃掉关键字 def
  auto Proto = ParsePrototype();
  if (!Proto)
    return nullptr;

  // 函数体就是一个表达式
  if (auto E = ParseExpression())
    return std::make_unique<FunctionAST>(std::move(Proto), std::move(E));
  return nullptr;
}
```

### extern 声明

```cpp
/// external ::= 'extern' prototype
/// 只声明、不定义，比如 extern sin(a); 表示「有一个外部函数叫 sin，接受一个参数」
static std::unique_ptr<PrototypeAST> ParseExtern() {
  getNextToken();                       // 吃掉关键字 extern
  return ParsePrototype();              // 只有原型，没有函数体
}
```

### 顶层表达式

```cpp
/// toplevelexpr ::= expression
/// 用户在提示符下直接输入 4+5，也包装成一个函数
static std::unique_ptr<FunctionAST> ParseTopLevelExpr() {
  if (auto E = ParseExpression()) {
    // 造一个名为 __anon_expr、没有参数的「匿名」原型
    auto Proto = std::make_unique<PrototypeAST>("__anon_expr",
                                                std::vector<std::string>());
    return std::make_unique<FunctionAST>(std::move(Proto), std::move(E));
  }
  return nullptr;
}
```

### 要点和扩展

- **为什么顶层表达式也要包成函数**：LLVM IR 里，可执行的代码都必须放在函数里，没有「游离」的语句。把 `4+5` 包成一个无参函数 `__anon_expr`，第 4 章 JIT 时就能编译这个函数、调用它、拿到结果 9。这是为后面铺路。
- **extern 的用途**：第 3、4 章会用它声明 C 标准库里的函数（比如 `sin`、`cos`），让 Kaleidoscope 代码可以直接调用它们。
- **原型参数不用逗号**：`def foo(x y)` 而调用时是 `foo(1, 2)`。这只是教程为了少写几行代码，你们的脚本语法不必照搬。

**对 payoff 脚本的启示**：`__anon_expr` 的做法对你们很有参考价值。payoff 脚本最终也要变成一个**入口函数**，比如签名为 `double payoff(const double* path, int nSteps)`。在 GPU 上，它会被每个线程调用一次，每个线程处理一条路径。设计时可以先想清楚：这个入口函数的参数是什么（路径数组、市场数据、合约参数），返回值是什么（一个现金流还是一组现金流）。

## 2.7 驱动程序：一个按首个 token 分派的循环

`MainLoop` 根据当前 token 决定调用哪个解析函数：`def` 走函数定义，`extern` 走声明，`;` 跳过，EOF 结束，其他一律当作顶层表达式。

```cpp
static void HandleDefinition() {
  if (ParseDefinition()) {
    fprintf(stderr, "Parsed a function definition.\n");
    // 第 3 章起，这里会拿解析出的 FunctionAST 去生成 IR
  } else {
    getNextToken();   // 出错恢复：跳过一个 token 再试，避免在同一个坏 token 上死循环
  }
}

static void HandleExtern() {
  if (ParseExtern()) {
    fprintf(stderr, "Parsed an extern\n");
  } else {
    getNextToken();
  }
}

static void HandleTopLevelExpression() {
  if (ParseTopLevelExpr()) {
    fprintf(stderr, "Parsed a top-level expr\n");
  } else {
    getNextToken();
  }
}

/// top ::= definition | external | expression | ';'
static void MainLoop() {
  while (true) {
    fprintf(stderr, "ready> ");   // 提示符
    switch (CurTok) {              // 按当前 token 分派
    case tok_eof:
      return;                      // 输入结束（终端里按 Ctrl-D）
    case ';':
      getNextToken();              // 顶层的分号直接忽略
      break;
    case tok_def:
      HandleDefinition();
      break;
    case tok_extern:
      HandleExtern();
      break;
    default:
      HandleTopLevelExpression();
      break;
    }
  }
}

int main() {
  // 安装标准二元运算符，1 是最低优先级
  BinopPrecedence['<'] = 10;
  BinopPrecedence['+'] = 20;
  BinopPrecedence['-'] = 20;
  BinopPrecedence['*'] = 40;

  fprintf(stderr, "ready> ");
  getNextToken();   // 「灌入」第一个 token：MainLoop 一开始就要看 CurTok，所以必须先读一个

  MainLoop();
  return 0;
}
```

### 编译和运行

第 2 章还没有用到任何 LLVM 库，只要普通的 C++ 编译器就行，Mac 自带的 clang++ 即可：

```bash
clang++ -std=c++17 -g -O3 toy.cpp -o toy
./toy
```

文件开头需要的头文件：`<cctype>`、`<cstdio>`、`<cstdlib>`、`<map>`、`<memory>`、`<string>`、`<vector>`。从第 3 章开始才需要用 Homebrew 的 LLVM 和 `llvm-config`。

### 读懂官方的示例输出

| 输入 | 输出 | 发生了什么 |
| --- | --- | --- |
| `def foo(x y) x+foo(y, 4.0);` | Parsed a function definition. | 正常解析。函数体里调用了自己，parser 并不关心，它只看语法 |
| `def foo(x y) x+y y;` | 定义 + 一个顶层表达式 | 函数体在 `x+y` 处结束（下一个 token `y` 不是运算符），多出来的 `y` 被当成了另一个顶层表达式 |
| `def foo(x y) x+y );` | 定义 + Error | 函数体在 `x+y` 处结束，然后 `)` 无法作为表达式开头，报错并跳过它 |
| `extern sin(a);` | ready> Parsed an extern | 正常解析，只是提示符顺序看起来怪（见下） |

第二、三行说明了一件事：**表达式在「下一个 token 不是运算符」时自动结束**，分号不是必须的。教程让顶层分号可选，是为了在交互模式下告诉 parser「我输完了」。否则输入 `4+5` 后，parser 会停下来等下一个 token，确认后面不是 `* 6` 之类的续写。

**为什么会出现 `ready> Parsed an extern`**：上一行出错后，`CurTok` 停在 `;` 上。循环打印 `ready> `，处理 `;` 时调用 `getNextToken()`，这时程序卡在这里等用户输入。用户敲下 `extern sin(a);` 回车后，循环进入下一轮，先打印新的 `ready> `，然后才解析 extern 并打印结果。归根到底，还是「总是多读一个 token」导致的。

### 要点和扩展

- **出错恢复的局限**：只跳过一个 token，所以一个错误可能引发一连串的后续报错。常见的改进是「跳到下一个分号或下一个 `def` 为止」，叫 panic-mode recovery。
- **解析结果被丢掉了**：`if (ParseDefinition())` 只用返回值判断成败，AST 没有保存，立刻被 unique_ptr 自动释放。第 3 章会在这里接上 codegen。

## 小结与练习

第 2 章做完，我们有了一个完整的 lexer + parser + AST，能判断输入是否合乎语法。下一章要给每个 AST 类加上 `codegen()`，把树变成 LLVM IR，从那里开始才真正接触 LLVM。

### 整体调用结构

顶层分派（MainLoop 只看当前 token，决定交给哪个解析函数）：

```
MainLoop  ── 看 CurTok 分派
 ├─ EOF 或 ';'   → 结束 / 吃掉跳过
 ├─ tok_def      → ParseDefinition    （原型 + 表达式）
 ├─ tok_extern   → ParseExtern        （只有原型）
 └─ 其他 token   → ParseTopLevelExpr  （表达式包成匿名函数）
```

三个解析函数最后都会走到 ParseExpression：ParseDefinition 用它解析函数体，ParseTopLevelExpr 直接调用它。下面把它展开。

```
ParseExpression  ── primary + 运算符串
 ├─ ParsePrimary  ── 看 CurTok 读一个单元
 │   ├─ 标识符 → ParseIdentifierExpr
 │   │            ├─ 后面不是 '(' → 变量引用
 │   │            └─ 后面是 '('   → 函数调用，每个参数 ↻ ParseExpression
 │   ├─ 数字   → ParseNumberExpr
 │   └─ '('    → ParseParenExpr ── ↻ ParseExpression 解析括号里的内容
 └─ ParseBinOpRHS ── 按优先级合并，可递归；每吃掉一个运算符，就调用一次 ParsePrimary 读右边
```

ParsePrimary、MainLoop 这类是分派者，只看 CurTok 决定交给谁；标 ↻ 的地方会回到 ParseExpression，形成递归。

### 一句话记住每个概念

- **AST**：只保留结构的语法树；括号和优先级已经体现在树的形状里。
- **递归下降**：一条语法规则一个函数，嵌套结构对应函数的递归调用。
- **一个 token 前瞻**：进入每个解析函数时 `CurTok` 是它的第一个 token，离开时停在它后面的第一个 token。
- **运算符优先级解析**：右边有更紧的运算符就递归先吃掉；递归时传 `TokPrec + 1` 保证左结合。

### 常见疑问

- **为什么到处是 `static`**：全局函数和变量加 `static` 表示「只在本文件内可见」，和匿名命名空间作用相同。它与第 1 章函数**内部**的 `static int LastChar` 是两回事：后者是让局部变量在多次调用之间保留值。
- **全局变量这么多正常吗**：`CurTok`、`IdentifierStr`、`NumVal` 都是全局的，是教程为了简短。正式代码一般把 lexer 和 parser 封装成类，这些状态都是成员变量。
- **`std::make_unique` 是什么**：在堆上新建一个对象并返回拥有它的 `unique_ptr`，相当于更安全的 `new`。

### 对 payoff 脚本的启示

你们已经有 AST 解释器，所以本章的内容主要用来「读懂自己的系统」。建议对照三件事：现有 AST 有哪些节点类型；节点里有没有类型信息；parser 的优先级和结合性规则。这三样决定了第 3 章的 codegen 在你们系统里要写多少代码。

### 动手练习

- [ ] 编译运行第 2 章代码，把官方示例输入都试一遍，确认自己能解释每一行输出。
- [ ] 在 `main()` 里加一行 `BinopPrecedence['/'] = 40;`，确认 `a/b` 能解析。想想为什么不用改 parser 代码。
- [ ] 给 AST 加一个 `print()` 虚函数，把解析出的树带括号打印出来，用 `a+b+(c+d)*e*f+g` 验证结果和 2.5 节的图一致。这是理解第 3 章 `codegen()` 的最佳热身：结构完全一样，只是从「打印」换成「生成指令」。
- [ ] 把递归里的 `TokPrec + 1` 改成 `TokPrec`，用 `print()` 观察 `a-b-c` 的树怎么变了。
