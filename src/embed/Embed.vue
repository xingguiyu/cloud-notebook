<script setup lang="ts">
// 只有编辑器的一页：原生外壳把笔记内容递进来，改动再递回去
import { ref } from 'vue'
import MarkdownEditor, { type FormatCommand } from '../components/MarkdownEditor.vue'
import { bodyOf, withFront } from '../front'
import { documentHtml } from '../docTemplates'
import { collectImages, renderHtml } from '../export'
import { prefs } from '../prefs'
import { post } from './shim'

const path = ref('')
const body = ref('')
const source = ref(false)
const loaded = ref(false)
const editor = ref<InstanceType<typeof MarkdownEditor>>()
/** 每篇笔记上次的完整原文：编辑器里只放正文，存回去时把开头的 front matter 原样拼上 */
const originals = new Map<string, string>()
/** 有改动、还没交给原生的笔记 */
const waiting = new Map<string, string>()
let timer: number | undefined

/** `note` 是这份内容所属的笔记：改动是攒一会儿才发的，发出来时可能已经换到另一篇了 */
function onChange(text: string, note: string) {
  const full = withFront(originals.get(note) ?? '', text)
  originals.set(note, full)
  if (note === path.value) body.value = text
  waiting.set(note, full)
  clearTimeout(timer)
  // 停笔 400ms 再交给原生保存，不是每个字都写一次盘
  timer = window.setTimeout(send, 400)
}
function send() {
  clearTimeout(timer)
  for (const [note, markdown] of waiting) post('change', { path: note, markdown })
  waiting.clear()
}

const api = {
  /** 打开一篇笔记，或者把正开着的这篇换成新内容（别的设备改的） */
  load(p: string, markdown: string) {
    api.flush()
    path.value = p
    originals.set(p, markdown)
    body.value = bodyOf(markdown)
    loaded.value = true
  },
  /** 所见即所得 / Markdown 源码 */
  setSource(on: boolean) {
    editor.value?.commit()
    source.value = on
  },
  /** 原生格式工具栏上的按钮 */
  exec(cmd: FormatCommand) {
    editor.value?.exec(cmd)
  },
  link(url: string) {
    editor.value?.setLink(url)
  },
  insert(markdown: string) {
    editor.value?.insertMarkdown(markdown)
  },
  /** 原生导航栏、状态栏、竖栏占掉的四边（点）：正文从它们下面滚过去，首尾和两侧让开 */
  insets(top: number, right: number, bottom: number, left: number) {
    const s = document.documentElement.style
    s.setProperty('--in-top', `${top}px`)
    s.setProperty('--in-right', `${right}px`)
    s.setProperty('--in-bottom', `${bottom}px`)
    s.setProperty('--in-left', `${left}px`)
  },
  /** 排版和编辑器相关的设置，字段名和桌面版的偏好一样 */
  setPrefs(p: Partial<typeof prefs>) {
    Object.assign(prefs, p)
  },
  /**
   * 导出用：排好版的完整网页。`inline` 把图片内嵌进去，离开应用也能看；
   * 不内嵌的给 PDF 用，图片由页面自己去加载，长笔记也不卡。
   */
  async html(p: string, markdown: string, title: string, template: string, inline: boolean) {
    return documentHtml(title, await renderHtml(bodyOf(markdown), p, inline ? 'inline' : 'link'), template)
  },
  /** 导出用：图片改写成 `assets/文件名`，连同要一起打包的文件清单 */
  bundle: (p: string, markdown: string) => collectImages(markdown, p),
  /** 外壳要立刻拿到最新内容（切到后台、换笔记、上锁之前） */
  flush() {
    editor.value?.commit()
    send()
  },
}
;(window as unknown as Record<string, unknown>).cnEditor = api
post('ready')
</script>

<template>
  <MarkdownEditor v-if="loaded" ref="editor" :key="path" :model-value="body" :source="source" :note-path="path" class="embed-editor" @update:model-value="onChange" />
</template>

<style>
html,
body,
#app {
  height: 100%;
  background: transparent !important;
}
.embed-editor {
  height: 100%;
}
/* 四边的 --in-* 由外壳给：导航栏和竖栏是半透明的玻璃，正文可以滚到它们下面 */
.md-wysiwyg .ProseMirror {
  padding: calc(var(--in-top, 0px) + 12px) calc(var(--in-right, 0px) + 22px) calc(var(--in-bottom, 0px) + 30vh) calc(var(--in-left, 0px) + 22px);
}
/* 宽的时候左边让出标题级别的位置，正文也不顶着边 */
@media (min-width: 560px) {
  .md-wysiwyg .ProseMirror {
    padding-left: calc(var(--in-left, 0px) + 52px);
    padding-right: calc(var(--in-right, 0px) + 52px);
  }
}
.embed-editor:has(.source-editor) {
  padding: var(--in-top, 0px) var(--in-right, 0px) var(--in-bottom, 0px) var(--in-left, 0px);
  box-sizing: border-box;
}
/* 用系统字号，跟着「设置 → 显示与亮度 → 文字大小」变 */
:root.embedded {
  -webkit-text-size-adjust: 100%;
}
</style>
