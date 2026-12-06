# 第 9 章：加调试信息（DWARF）

> 完整版（带解释和扩展）在 Claude Doc「LLVM Kaleidoscope 教程精读」的第 9 章 tab：
> https://claude.ai/artifact/4xVP5vV9CURB1kfStfBQC2
> 本文件是本地速查版。示例输出来自 LLVM 20，Homebrew 新版应基本一致。

## 本章做了什么

- 不再 JIT，把整个文件编译成一个模块，IR 打到 stderr。顶层表达式包成 `main`。
- 关掉优化：变量留在 alloca 里，调试信息最简单。
- 用 `DIBuilder` 生成调试元数据，最后变成 DWARF，lldb 可以按 `.ks` 行号下断点、`p x` 看变量。

## 骨架

```
DIBuilder
 └─ DICompileUnit        一个模块一个（文件名、producer、isOptimized、emissionKind）
     └─ DISubprogram     每个函数一个，TheFunction->setSubprogram(SP)
         ├─ DILocation   每条指令：行、列、scope
         └─ DILocalVariable  每个变量（参数用 createParameterVariable）
```

结束前必须 `DBuilder->finalize()`。

## 位置从 lexer 一路传下来

```cpp
struct SourceLocation { int Line; int Col; };
static SourceLocation CurLoc;           // 当前 token 起点
static SourceLocation LexLoc = {1, 0};  // lexer 读到哪了

static int advance() {                  // 替代 getchar()，顺便更新行列
  int LastChar = getchar();
  if (LastChar == '\n' || LastChar == '\r') { LexLoc.Line++; LexLoc.Col = 0; }
  else LexLoc.Col++;
  return LastChar;
}
// gettok() 跳过空白后：CurLoc = LexLoc;

class ExprAST {
  SourceLocation Loc;
public:
  ExprAST(SourceLocation Loc = CurLoc) : Loc(Loc) {}  // 建节点时自动记位置
  int getLine() const { return Loc.Line; }
  int getCol()  const { return Loc.Col; }
};
```

## emitLocation：给后续指令打标

```cpp
void DebugInfo::emitLocation(ExprAST *AST) {
  if (!AST)                                     // 清空：函数序言不带位置，
    return Builder->SetCurrentDebugLocation(DebugLoc());  // 断点会跳过它
  DIScope *Scope = LexicalBlocks.empty() ? TheCU : LexicalBlocks.back();
  Builder->SetCurrentDebugLocation(
      DILocation::get(Scope->getContext(), AST->getLine(), AST->getCol(), Scope));
}
```

IRBuilder 记着「当前调试位置」，之后建的每条指令自动带上。所以每个 `codegen()` 开头加 `KSDbgInfo.emitLocation(this);`。

## 参数变量

```cpp
DILocalVariable *D = DBuilder->createParameterVariable(
    SP, Arg.getName(), ++ArgIdx, Unit, LineNo, KSDbgInfo.getDoubleTy(), true);
DBuilder->insertDeclare(Alloca, D, DBuilder->createExpression(),   // 「变量 D 存在 Alloca 里」
                        DILocation::get(SP->getContext(), LineNo, 0, SP),
                        Builder->GetInsertBlock());
```

变量有固定内存位置（alloca）时，调试信息只需一句「它在这块内存」。跑了 mem2reg 之后就复杂得多。

## 实际输出（fib.ks）

```
1  def fib(x)
2    if x < 3 then
3      1
4    else
5      fib(x-1)+fib(x-2);
6
7  fib(10)
```

```bash
./toy < fib.ks 2> fib.ll
```

```llvm
define double @fib(double %x) !dbg !3 {
entry:
  %x1 = alloca double, align 8
    #dbg_declare(ptr %x1, !8, !DIExpression(), !9)
  store double %x, ptr %x1, align 8
  %x2 = load double, ptr %x1, align 8, !dbg !10           ; 第2行第6列：x
  %cmptmp = fcmp ult double %x2, 3.000000e+00, !dbg !11   ; 第2行第10列：<
  ...
!3  = distinct !DISubprogram(name: "fib", ..., line: 1, ...)
!8  = !DILocalVariable(name: "x", arg: 1, scope: !3, file: !2, line: 1, type: !6)
!10 = !DILocation(line: 2, column: 6, scope: !3)
!11 = !DILocation(line: 2, column: 10, scope: !3)
```

版本差异：官方教程里是 `call void @llvm.dbg.declare(metadata ptr %x1, ...)`，LLVM 19 起默认打印成 `#dbg_declare(...)`（debug records），语义相同。

## 用 lldb 调

```bash
clang++ fib.ll -g -o fib
lldb ./fib
(lldb) b fib.ks:5
(lldb) r
(lldb) p x
(lldb) bt
```

## 对 payoff 编译器的启示

1. 从第一天就让 AST 带位置：报错要用，以后加调试信息也只是写进 IR。
2. 先在 CPU 上带调试信息编译，用 lldb 按脚本行号单步，和解释器逐步对数。
3. GPU：NVPTX 能把调试信息带进 PTX（`.loc`），配 cuda-gdb / Nsight 调试，但要关优化，只用于 debug 模式。
4. `emissionKind = LineTablesOnly`：只留行号表，开优化影响很小，profiler 能把热点对回脚本行。

## 练习

1. 改 fib.ks，验证每个 `!DILocation` 的行列号。
2. 改成 `DICompileUnit::LineTablesOnly`，比较剩下的元数据。
3. 给 `VarExprAST::codegen` 的局部变量加 `createAutoVariable` + `insertDeclare`。
4. 打开第 4 章的优化 pass，看 lldb 里 `p x` 是否变成 `<optimized out>`。

## 全书回顾

| 章 | 内容 | 对应 payoff 编译器 |
|---|---|---|
| 2 | lexer / parser / AST | 已有，可复用 |
| 3 | AST → IR | codegen 层核心 |
| 4 | 优化 pass、ORC JIT | CPU JIT 与结果核对 |
| 5 | if/for：基本块、br、phi | 条件与循环；GPU 注意 select vs 分支 |
| 6 | 自定义运算符 | 语言扩展、内置函数 |
| 7 | alloca + mem2reg | 前端只管 alloca，SSA 交给 LLVM |
| 8 | TargetMachine、NVPTX | 通往 PTX/GPU |
| 9 | 调试信息 | 调试/profiling 对回脚本行号 |

下一步：最小 payoff 子集 → codegen 到 CPU JIT 对数 → 包成 kernel（见 Chapter8/payoff_kernel.ll）→ CUDA driver API 加载 PTX → 缓存、libdevice、fast-math、NaN 语义。
