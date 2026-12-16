// 把证件夹的条目类型和字段（src/safe/templates.ts，桌面版用的那份）导出成 JSON，给原生版用：定义只维护一份。
// 用法：node scripts/apple-templates.mjs [--check]（--check 只核对是否过期）
import { readFileSync, writeFileSync } from 'node:fs'
import { createServer } from 'vite'

const out = 'apple/CloudNotebook/safe-types.json'
const server = await createServer({
  configFile: false, appType: 'custom', logLevel: 'error', server: { middlewareMode: true, hmr: false, ws: false }, optimizeDeps: { noDiscovery: true },
  plugins: [{
    // 原生版自己管翻译，这里导出中文原文；`原文||说明` 只留前半
    name: 'plain-i18n', enforce: 'pre',
    resolveId: (id) => (id.endsWith('/i18n') ? '\0i18n' : undefined),
    load: (id) => (id === '\0i18n' ? "export const t = (s) => s.split('||')[0]" : undefined),
  }],
})
const m = await server.ssrLoadModule('/src/safe/templates.ts')
await server.close()
const json = JSON.stringify({ groups: m.GROUPS, types: m.TYPES }, null, 1) + '\n'
if (process.argv.includes('--check')) {
  if (readFileSync(out, 'utf8') !== json) {
    console.error(`${out} 过期了，请运行 node scripts/apple-templates.mjs`)
    process.exit(1)
  }
} else writeFileSync(out, json)
console.log(`${m.TYPES.length} 种条目`)
process.exit(0)
