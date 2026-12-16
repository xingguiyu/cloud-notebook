#!/usr/bin/env python3
"""核对原生版的英文词表（apple/CloudNotebook/en.lproj/Localizable.strings）有没有漏译、有没有多余。

界面文字从编译产物里取（Xcode 编译时给每个 Swift 文件生成一份 .stringsdata），所以要先编译过：
iPhone 和 Mac 的界面不完全一样，两边都编译过，清单才全。核心（core/）的报错是中文原文，也在这里核对。"""
import glob, json, os, re, sys

os.chdir(os.path.join(os.path.dirname(__file__), '..'))
CJK = re.compile('[\u4e00-\u9fff]')
TABLE = 'apple/CloudNotebook/en.lproj/Localizable.strings'
need = {}
files = glob.glob('apple/build/Build/Intermediates.noindex/**/*.stringsdata', recursive=True)
if not files: sys.exit('先编译一次原生版（pnpm apple:install，或在 Xcode 里编译）')
for f in files:
    if 'SelfTest' in f: continue
    for table, items in json.load(open(f, encoding='utf-8')).get('tables', {}).items():
        for i in items:
            if CJK.search(i['key']): need[i['key']] = os.path.basename(f)
for f in glob.glob('core/src/*.rs'):
    s = open(f, encoding='utf-8').read().split('#[cfg(test)]\nmod tests')[0]
    if os.path.basename(f) in ('docs.rs', 'i18n.rs', 'mcp.rs'): continue
    for m in re.findall(r'(?:Err\(|"err": |ok_or\(|map_err\(\|_\| |ok_or_else\(\|\| )"([^"{]+)"', s):
        if CJK.search(m): need[m] = os.path.basename(f)
for f in glob.glob('apple/CloudNotebook/*.swift'):
    if 'SelfTest' in f: continue
    for m in re.findall(r'CoreError\("([^"\\]+)"\)', open(f, encoding='utf-8').read()):
        if CJK.search(m): need[m] = os.path.basename(f)
text = open(TABLE, encoding='utf-8').read() if os.path.exists(TABLE) else ''
unq = lambda s: s.replace('\\"', '"').replace('\\n', '\n').replace('\\\\', '\\')
have = {unq(k) for k in re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=', text, re.M)}
loose = []
for f in glob.glob('apple/CloudNotebook/*.swift'):
    if 'SelfTest' in f: continue
    for n, line in enumerate(open(f, encoding='utf-8'), 1):
        for m in re.findall(r'"((?:[^"\\]|\\.)*)"', line.split('//')[0] if '://' not in line else line):
            if CJK.search(m) and '\\(' not in m and unq(m) not in need and 'fatalError' not in line and 'hasPrefix' not in line: loose.append(f'{os.path.basename(f)}:{n} {m}')
for x in loose: print('没有走翻译', x)
missing = sorted(set(need) - have)
for k in missing: print('缺  ', need[k], json.dumps(k, ensure_ascii=False))
extra = sorted(have - set(need))
for k in extra: print('多余', json.dumps(k, ensure_ascii=False))
print(f'共 {len(need)} 条，缺 {len(missing)} 条，多余 {len(extra)} 条')
sys.exit(bool(missing))
