import { createApp } from 'vue'
import '../native/native.css'
import '../prefs'
import Embed from './Embed.vue'
import { lang, t } from '../i18n'
import { post } from './shim'

const app = createApp(Embed)
app.config.globalProperties.$t = t
document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en'
document.documentElement.classList.add('touch', 'embedded')
app.config.errorHandler = (err) => post('error', { message: String((err as Error)?.stack ?? err) })
app.mount('#app')
