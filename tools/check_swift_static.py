#!/usr/bin/env python3
"""影调即传静态检查:在无 Xcode 环境拦截历次真机编译错误类型。
用法: python3 tools/check_swift_static.py [项目根,默认脚本上级目录]
退出码 0=通过,1=有问题。每次打包前必须跑。
覆盖:
 1. SwiftUI .frame 参数顺序(minWidth 必须在 maxWidth 前等)+已知修饰符/构造器参数顺序
 2. 同一调用重复参数标签
 3. guard/if let 同名重复绑定(条件绑定非可选错误)
 4. 运算符单侧空格(!= 必须两侧一致)
 5. 字符串双重转义插值 \\\\( 
 6. 括号平衡(忽略字符串/注释)
 7. some View 计算属性顶层 if/else 缺 @ViewBuilder(分支类型不一致)
 8. BuiltInRecipes r(...) 预设参数顺序
"""
import pathlib, re, sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "ZTransfer"
problems = []

def report(p, line, msg):
    problems.append(f"{p.relative_to(ROOT)}:{line}: {msg}")

def strip_strings_comments(s):
    """Blank out string/comment contents, preserving length/newlines."""
    out = list(s); i = 0; n = len(s)
    while i < n:
        if s.startswith("//", i):
            while i < n and s[i] != "\n": out[i] = " "; i += 1
        elif s.startswith("/*", i):
            depth = 1; out[i] = out[i+1] = " "; i += 2
            while i < n and depth:
                if s.startswith("/*", i): depth += 1; out[i] = out[i+1] = " "; i += 2
                elif s.startswith("*/", i): depth -= 1; out[i] = out[i+1] = " "; i += 2
                else:
                    if s[i] != "\n": out[i] = " "
                    i += 1
        elif s.startswith('"""', i):
            j = s.find('"""', i + 3); j = n if j < 0 else j + 3
            for k in range(i, j):
                if s[k] != "\n": out[k] = " "
            i = j
        elif s[i] == '"':
            j = i + 1
            while j < n and s[j] != "\n":
                if s[j] == "\\":
                    if j + 1 < n and s[j+1] == "(":
                        # interpolation: keep code, skip balanced parens
                        d = 1; j += 2
                        while j < n and d:
                            if s[j] == "(": d += 1
                            elif s[j] == ")": d -= 1
                            j += 1
                        continue
                    j += 2; continue
                if s[j] == '"': j += 1; break
                j += 1
            for k in range(i, min(j, n)):
                if s[k] != "\n": out[k] = " "
            i = j
        else:
            i += 1
    return "".join(out)

def top_level_labels(args):
    parts, depth, cur = [], 0, ""
    for c in args:
        if c in "([{": depth += 1
        elif c in ")]}": depth -= 1
        if c == "," and depth == 0:
            parts.append(cur); cur = ""
        else:
            cur += c
    if cur.strip(): parts.append(cur)
    labels = []
    for part in parts:
        m = re.match(r"\s*([A-Za-z_]\w*)\s*:(?!=)", part)
        labels.append(m.group(1) if m else None)
    return labels

def call_args(s, open_idx):
    """open_idx at '('; return (args_text, end_idx) or (None,None)."""
    depth = 0
    for j in range(open_idx, len(s)):
        if s[j] == "(": depth += 1
        elif s[j] == ")":
            depth -= 1
            if depth == 0:
                return s[open_idx+1:j], j
    return None, None

# 已知签名参数顺序(标签子集必须按此序出现)
DOT_SIGS = {
    "frame": None,  # 特殊处理
    "fixedSize": ["horizontal", "vertical"],
    "offset": ["x", "y"], "position": ["x", "y"],
    "shadow": ["color", "radius", "x", "y"],
    "border": ["color", "width"],
    "overlay": ["alignment", "content"], "background": ["alignment", "content"],
    "clipShape": ["style"], "contentShape": ["eoFill"],
    "scaleEffect": ["x", "y", "anchor"],
    "rotationEffect": ["anchor"],
    "animation": ["value"],
    "sheet": ["isPresented", "item", "onDismiss", "content"],
    "fullScreenCover": ["isPresented", "item", "onDismiss", "content"],
    "popover": ["isPresented", "attachmentAnchor", "arrowEdge", "content"],
    "onChange": ["of", "initial"],
    "task": ["priority", "id"],
    "onTapGesture": ["count", "perform"],
    "onLongPressGesture": ["minimumDuration", "maximumDistance", "pressing", "perform"],
    "gesture": ["including"], "simultaneousGesture": ["including"],
    "highPriorityGesture": ["including"],
    "searchable": ["text", "placement", "prompt"],
    "aspectRatio": ["contentMode"],
    "padding": ["length"],
    "lineLimit": ["reservesSpace"],
    "truncationMode": [], "multilineTextAlignment": [],
    "alert": ["isPresented", "actions", "message"],
    "confirmationDialog": ["isPresented", "titleVisibility", "actions", "message"],
}
CTOR_SIGS = {
    "VStack": ["alignment", "spacing"], "HStack": ["alignment", "spacing"],
    "ZStack": ["alignment"], "LazyVStack": ["alignment", "spacing", "pinnedViews"],
    "LazyHStack": ["alignment", "spacing", "pinnedViews"],
    "LazyVGrid": ["columns", "alignment", "spacing", "pinnedViews"],
    "LazyHGrid": ["rows", "alignment", "spacing", "pinnedViews"],
    "GridItem": ["spacing", "alignment"],
    "ScrollView": ["axes", "showsIndicators"],
    "TextField": ["text", "prompt"], "SecureField": ["text", "prompt"],
    "Toggle": ["isOn"], "Picker": ["selection"],
    "Slider": ["value", "in", "step", "onEditingChanged"],
    "Label": ["title", "systemImage", "image"],
    "Image": ["systemName", "uiImage", "cgImage", "scale", "label"],
    "ProgressView": ["value", "total", "label", "currentValueLabel"],
    "NavigationLink": ["destination", "value", "label"],
    "ForEach": ["id", "content"],
    "r": ["c", "s", "temp", "tint", "fade", "vig", "grain", "exp", "mono",
          "split", "hiTone", "hi", "sh", "bp", "vib", "sepia",
          "hR", "hSkin", "hY", "hG", "hB", "sR", "sSkin", "sY", "sG", "sB"],
}
FRAME_FLEX = ["minWidth", "idealWidth", "maxWidth", "minHeight", "idealHeight", "maxHeight", "alignment"]
FRAME_FIXED = ["width", "height", "alignment"]

def check_order(p, line, name, labels, sig):
    seen = [l for l in labels if l]
    if len(seen) != len(set(seen)):
        report(p, line, f"{name} 重复参数标签 {seen}")
    idx = [sig.index(l) for l in seen if l in sig]
    if idx != sorted(idx):
        report(p, line, f"{name} 参数顺序错误 {seen},应按 {sig}")

for p in sorted(SRC.rglob("*.swift")):
    raw = p.read_text()
    s = strip_strings_comments(raw)
    lines = s.split("\n")

    # 6 括号平衡
    for a, b in [("(", ")"), ("[", "]"), ("{", "}")]:
        if s.count(a) != s.count(b):
            report(p, 1, f"括号不平衡 {a}{b}: {s.count(a)} vs {s.count(b)}")

    # 5 双重转义插值(原文查;正则字面量等极少数合法情形需人工确认)
    for m in re.finditer(r'"[^"\n]*\\\\\(', raw):
        report(p, raw[:m.start()].count("\n") + 1, "疑似双重转义插值 \\\\( ")

    # 4 运算符单侧空格
    for i, ln in enumerate(lines, 1):
        for m in re.finditer(r"(?<![=!<>+\-*/%&|^~])(\S)(==|!=|<=|>=|&&|\|\|)(\S)", ln):
            # a==b 两侧都无空格合法;仅一侧有空格才报错,由下面两式捕获
            pass
        for pat in [r"(?<![<>=!])\S (==|!=|<=|>=|&&|\|\|)(?![<>=])\S", r"(?<![<>=!])\S(==|!=|<=|>=|&&|\|\|)(?![<>=]) \S"]:
            for m in re.finditer(pat, ln):
                if any(x in ln for x in ("===","!==",">>=","<<=")): continue
                report(p, i, f"运算符单侧空格: {ln.strip()[:80]}")

    # 3 guard/if let 重复绑定
    for m in re.finditer(r"\b(?:guard|if)\s+((?:let|var)\s+[^={]+?)(?:\belse\b|\{)", s, re.S):
        names = re.findall(r"\b(?:let|var)\s+([A-Za-z_]\w*)", m.group(1))
        # shorthand `let x` 后再 `let x` / `let x = ..., let x`
        if len(names) != len(set(names)):
            report(p, s[:m.start()].count("\n") + 1, f"条件绑定同名重复 {names}")

    # 1/2 参数顺序
    for m in re.finditer(r"(\.?)([A-Za-z_]\w*)\s*\(", s):
        name, dotted = m.group(2), m.group(1) == "."
        sig = DOT_SIGS.get(name) if dotted else CTOR_SIGS.get(name)
        if name == "frame" and dotted:
            args, _ = call_args(s, m.end() - 1)
            if args is None: continue
            labels = [l for l in top_level_labels(args) if l]
            line = s[:m.start()].count("\n") + 1
            if "in" in labels: continue  # frame(in:) 坐标空间
            flex = [l for l in labels if l in FRAME_FLEX and l != "alignment"]
            fixed = [l for l in labels if l in ("width", "height")]
            if flex and fixed:
                report(p, line, f"frame 混用固定/弹性参数 {labels}")
            sig2 = FRAME_FIXED if fixed else FRAME_FLEX
            check_order(p, line, ".frame", labels, sig2)
        elif sig:
            # 跳过声明处 func name(
            if re.search(r"\bfunc\s+$", s[max(0, m.start()-6):m.start()]): continue
            args, _ = call_args(s, m.end() - 1)
            if args is None: continue
            labels = top_level_labels(args)
            # r(...) 仅限 BuiltInRecipes 预设
            if name == "r" and p.name != "BuiltInRecipes.swift": continue
            check_order(p, s[:m.start()].count("\n") + 1,
                        ("." if dotted else "") + name, labels, sig)

    # 7 some View 顶层 if/else 缺 @ViewBuilder
    for m in re.finditer(r"(?m)^([ \t]*)(?:private\s+|fileprivate\s+)?var\s+(?!body\b)\w+\s*:\s*some View\s*\{\s*\n([ \t]*)(if|switch)\b", s):
        before = s[max(0, m.start()-200):m.start()]
        if "@ViewBuilder" not in before.split("\n\n")[-1]:
            report(p, s[:m.start()].count("\n") + 1,
                   "some View 计算属性顶层 if/switch,确认已加 @ViewBuilder")

if problems:
    print(f"静态检查未通过:{len(problems)} 处")
    for x in problems: print(" ", x)
    sys.exit(1)
print(f"静态检查通过:{len(list(SRC.rglob('*.swift')))} 个 Swift 文件")
