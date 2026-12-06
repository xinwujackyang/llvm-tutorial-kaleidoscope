# LLVM Kaleidoscope 教程学习笔记

这是我跟着 LLVM 官方 Kaleidoscope 教程学习时的个人笔记和练习代码，**仅作学习用途**。这里不是原创项目，也不打算长期维护；正式内容请以官方教程为准。

## 内容

- `Chapter2/` – `Chapter9/`：各章的 `toy.cpp`（照教程写，部分地方为 LLVM 18/20 的 API 改过）和中文精读笔记 `README.md`
- `include/KaleidoscopeJIT.h`：教程用的 JIT 头文件，来自 LLVM 源码，做了少量 API 适配
- `Chapter8/main.cpp`、`Chapter8/payoff_kernel.ll`：自己加的小例子

各章笔记是在 Claude 的协助下整理的，可能有错误或疏漏。

## 编译

需要本机装好 LLVM（例如 `brew install llvm`），然后在章节目录里运行：

```bash
clang++ -g -O3 toy.cpp `llvm-config --cxxflags --ldflags --system-libs --libs all` -o toy
```

## 引用与致谢

教程和原始代码来自 LLVM 项目：

- Chris Lattner, Erick Tryzelaar. *My First Language Frontend with LLVM Tutorial (Kaleidoscope).* LLVM Project.
  https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/index.html
- 原始示例代码：[`llvm-project/llvm/examples/Kaleidoscope`](https://github.com/llvm/llvm-project/tree/main/llvm/examples/Kaleidoscope)

LLVM 的代码以 [Apache License v2.0 with LLVM Exceptions](https://llvm.org/LICENSE.txt) 发布，本仓库中由 LLVM 代码改写而来的部分（各章 `toy.cpp`、`KaleidoscopeJIT.h`）也遵循这一许可证。
