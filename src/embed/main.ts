import { createApp } from 'vue'
import '../native/native.css'
import '../prefs'
import Embed from './Embed.vue'
import { lang, t } from '../i18n'

const app = createApp(Embed)
app.config.globalProperties.$t = t
document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en'
document.documentElement.classList.add('touch', 'embedded')
app.mount('#app')
