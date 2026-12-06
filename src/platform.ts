import { reactive } from 'vue'

/** 运行在手机 / 平板上（iPadOS 的 WebView 会自称 Macintosh，用触摸点判断） */
export const isMobile =
  /iPhone|iPad|iPod|Android/i.test(navigator.userAgent) || (navigator.maxTouchPoints > 1 && /Macintosh/.test(navigator.userAgent))

/** 屏幕当前的状态，由 main.ts 向系统问来后更新 */
export const screen = reactive({
  /** 系统的竖向状态栏在哪一边（折叠屏展开横拿时）。有它的时候，编辑区的按钮竖排在它下面，顶上不再留一条 */
  rail: '' as '' | 'left' | 'right',
})
