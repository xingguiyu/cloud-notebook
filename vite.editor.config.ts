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
      { find: '@tauri-apps/api/core', replacement: shim },
      { find: '@tauri-apps/api/event', replacement: shim },
      { find: '@tauri-apps/api/webview', replacement: shim },
      { find: '@tauri-apps/plugin-opener', replacement: shim },
    ],
  },
  build: {
    outDir: 'apple/CloudNotebook/Editor',
    emptyOutDir: true,
    rollupOptions: { input: resolve(__dirname, 'apple/editor/index.html') },
  },
})
