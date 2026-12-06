<script setup lang="ts">
// 只有编辑器的一页：原生外壳把笔记内容递进来，改动再递回去
import { ref } from 'vue'
import MarkdownEditor from '../components/MarkdownEditor.vue'
import { post } from './shim'

const path = ref('')
const body = ref('')
const source = ref(false)
const loaded = ref(false)
let timer: number | undefined

function onChange(md: string) {
  body.value = md
  clearTimeout(timer)
  // 停笔 400ms 再交给原生保存，不是每个字都写一次盘
  timer = window.setTimeout(() => post('change', { path: path.value, markdown: md }), 400)
}

const api = {
  /** 打开一篇笔记 */
  load(p: string, markdown: string) {
    clearTimeout(timer)
    path.value = p
    body.value = markdown
    loaded.value = true
  },
  /** 所见即所得 / Markdown 源码 */
  setSource(on: boolean) {
    source.value = on
  },
  /** 外壳要立刻拿到最新内容（切到后台、换笔记之前） */
  flush() {
    clearTimeout(timer)
    if (loaded.value) post('change', { path: path.value, markdown: body.value })
  },
}
;(window as unknown as Record<string, unknown>).cnEditor = api
post('ready')
</script>

<template>
  <MarkdownEditor v-if="loaded" :key="path" :model-value="body" :source="source" :note-path="path" class="embed-editor" @update:model-value="onChange" />
</template>

<style>
html,
body,
#app {
  height: 100%;
  background: transparent;
}
.embed-editor {
  height: 100%;
}
/* 上下留出原生导航栏和工具栏的位置由外壳通过安全区给，这里只管正文两侧的边距 */
.md-wysiwyg .ProseMirror {
  padding: 12px 22px 40vh;
}
</style>
