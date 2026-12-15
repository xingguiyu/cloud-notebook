import { defineConfig } from 'vite'
import vue from '@vitejs/plugin-vue'
import { resolve } from 'node:path'

// 原生外壳（apple/）里嵌入的编辑器：只打包编辑器这一个组件，Tauri 的模块换成发给原生一侧的桥
const shim = resolve(__dirname, 'src/embed/shim.ts')
export default defineConfig({
  plugins: [vue()],
  base: './',
  resolve: {
    alias: [
      // 编辑器用到的 Tauri 模块一律换成桥；漏掉一个，页面一打开就会报错、整片空白
      { find: /^@tauri-apps\/.*$/, replacement: shim },
      // 标题左边的 H1–H6 标记点开的是桌面的原生菜单，原生外壳里用键盘上方的格式工具栏
      { find: /^(\.\.?\/)+native\/menu$/, replacement: shim },
    ],
  },
  build: {
    outDir: 'apple/CloudNotebook/Editor',
    emptyOutDir: true,
    rollupOptions: { input: resolve(__dirname, 'apple/editor/index.html') },
  },
})
