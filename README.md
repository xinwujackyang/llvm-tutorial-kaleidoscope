# LLVM Kaleidoscope Tutorial – Study Notes

These are my personal notes and exercise code from working through the official LLVM Kaleidoscope tutorial. **This repository is a learning resource only.** It is not an original project and is not actively maintained; please refer to the official tutorial for authoritative content.

## Contents

- `Chapter2/` – `Chapter9/`: each chapter's `toy.cpp` (following the tutorial, with small API adjustments for LLVM 18/20) and a study-notes `README.md` (in Chinese)
- `include/KaleidoscopeJIT.h`: the JIT header used by the tutorial, taken from the LLVM source with minor API adaptations
- `Chapter8/main.cpp`, `Chapter8/payoff_kernel.ll`: small examples of my own

The chapter notes were compiled with help from Claude and may contain errors or omissions.

## Building

With LLVM installed (e.g. `brew install llvm`), run this inside a chapter directory:

```bash
clang++ -g -O3 toy.cpp `llvm-config --cxxflags --ldflags --system-libs --libs all` -o toy
```

## Citation and Acknowledgments

The tutorial and original code come from the LLVM Project:

- Chris Lattner, Erick Tryzelaar. *My First Language Frontend with LLVM Tutorial (Kaleidoscope).* LLVM Project.
  https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/index.html
- Original example code: [`llvm-project/llvm/examples/Kaleidoscope`](https://github.com/llvm/llvm-project/tree/main/llvm/examples/Kaleidoscope)

LLVM is released under the [Apache License v2.0 with LLVM Exceptions](https://llvm.org/LICENSE.txt). The parts of this repository derived from LLVM code (each chapter's `toy.cpp` and `KaleidoscopeJIT.h`) are covered by the same license.
