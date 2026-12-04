import { invoke } from '@tauri-apps/api/core'
import { createApp } from 'vue'
import { isMobile } from './platform'
import './native/native.css'
import { installNativeBehavior } from './native/native'
import './prefs'
import App from './App.vue'
import { lang, t } from './i18n'

installNativeBehavior()

// 运行时错误转发到终端，白屏时能看到原因
const report = (msg: string) => invoke('js_error', { message: msg }).catch(() => {})
window.addEventListener('error', (e) => report(`${e.message} @ ${e.filename}:${e.lineno}`))
window.addEventListener('unhandledrejection', (e) => report(`未处理的 Promise 异常：${e.reason?.stack ?? e.reason}`))

const app = createApp(App)
app.config.globalProperties.$t = t
document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en'
app.config.errorHandler = (err, _vm, info) => report(`Vue ${info}: ${(err as Error)?.stack ?? err}`)
app.mount('#app')

if (isMobile) {
  document.documentElement.classList.add('touch')
  // 键盘弹出时网页本身不会变矮，底部的内容（格式工具栏、正在输入的那一行）会被键盘盖住。
  // 把界面的高度跟到「看得见的那一块」上，并且不让系统为了露出光标而把整页往上推。
  const vv = window.visualViewport
  if (vv) {
    const fit = () => {
      document.documentElement.style.setProperty('--vvh', `${Math.round(vv.height)}px`)
      document.documentElement.classList.toggle('kb', window.innerHeight - vv.height > 120)
      if (window.scrollY || vv.offsetTop) window.scrollTo(0, 0)
    }
    vv.addEventListener('resize', fit)
    vv.addEventListener('scroll', fit)
    fit()
  }
}
