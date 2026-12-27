// Run the shipped action with an in-memory Omni Automation host and synthetic tasks.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { runInNewContext } from "node:vm"
import { test } from "node:test"

const plist = fileURLToPath(new URL("../Config/Info.plist", import.meta.url))
const manifest = JSON.parse(execFileSync("/usr/bin/plutil", ["-extract", "PaperIsleOmniCompanion", "json", "-o", "-", plist]))
assert.match(manifest.file, /^[\p{L}\p{N}_-]+\.omnifocusjs$/u)
const source = readFileSync(new URL("../Resources/" + manifest.file, import.meta.url), "utf8")
assert.equal(createHash("sha256").update(source).digest("hex"), manifest.sha256)

function fixture(open = () => true) {
    const urls = [], messages = []
    const action = runInNewContext(source, {
        PlugIn: { Action: class { constructor(run) { this.run = run } } },
        URL: { fromString(value) { urls.push(value); return { open } } },
        Alert: class { constructor(title, body) { messages.push([title, body]) } async show() {} }
    }, { timeout: 1000 })
    return { action, urls, messages }
}

const choose = primaryKey => ({
    tasks: [{ id: { primaryKey }, get name() { throw new Error("不要读取标题") },
              get note() { throw new Error("不要读取备注") } }], projects: []
})
test("仅交付单条合法标识，不读取标题和备注", async () => {
    for (const id of ["Aa1_-", "z".repeat(128)]) {
        const {action, urls, messages} = fixture()
        assert.equal(action.validate(choose(id)), true)
        await action.run(choose(id))
        assert.deepEqual(urls, ["paperisle://omnifocus/task/" + id])
        assert.equal(messages.length, 0)
    }
})
test("空选、多选、项目与非法输入不触发 URL", async () => {
    for (const selection of [null, {}, { tasks: [] }, { tasks: [{}, {}] },
        { ...choose("id"), projects: [{}] }, { tasks: [{ get id() { throw new Error("私密信息") } }] },
        ...["", "a.1", "a\n", "%41", "a/b", "a?", "x".repeat(129), {}, 5].map(choose)]) {
        const { action, urls, messages } = fixture()
        assert.equal(action.validate(selection), false)
        await action.run(selection)
        assert.deepEqual(urls, [])
        assert.equal(messages.length, 1)
        assert.ok(!JSON.stringify(messages).includes("私密信息"))
    }
})
test("执行时重验，打开失败不重试、不返回宿主错误", async () => {
    for (const open of [() => false, () => { throw new Error("模拟隐私") },
                        async () => { throw new Error("模拟隐私") }]) {
        const { action, urls, messages } = fixture(open)
        const selection = choose("id")
        assert.ok(action.validate(selection))
        selection.tasks.push({})
        await action.run(selection)
        assert.equal(urls.length, 0)
        await action.run(choose("id"))
        assert.equal(urls.length, 1)
        assert.equal(messages.length, 2)
        assert.ok(!JSON.stringify(messages).includes("模拟隐私"))
    }
})
