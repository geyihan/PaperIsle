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

function fixture(open = () => true, extras = {}) {
    const urls = [], messages = []
    const action = runInNewContext(source, {
        ...extras,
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
test("空选、无效对象、混选与非法输入不触发 URL", async () => {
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

const tasks = ids => ({ tasks: ids.map(id => choose(id).tasks[0]), projects: [] })
const project = id => ({ projects: choose(id).tasks, tasks: [] })

test("多选保序，项目与任务使用独立入口，始终只交付一次", async () => {
    for (const ids of [["Z", "a", "A"], Array.from({ length: 12 }, (_, i) => "id" + i)]) {
        const { action, urls } = fixture()
        const selection = tasks(ids)
        assert.equal(action.validate(selection), true)
        await action.run(selection)
        assert.deepEqual(urls, ["paperisle://omnifocus/tasks/" + ids.join(",")])
    }
    const { action, urls } = fixture()
    assert.equal(action.validate(project("Proj")), true)
    await action.run(project("Proj"))
    assert.deepEqual(urls, ["paperisle://omnifocus/project/Proj"])
})

test("拒绝混选、重复标识、历史实例、超限与撤销的选择", async () => {
    const pair = tasks(["task", "other"])
    for (const selection of [tasks(["id", "id"]), tasks(["a", "b.1"]), tasks(["a", "b,c"]),
            tasks(Array.from({ length: 13 }, (_, i) => "id" + i)), project("bad/path"),
            {...pair, projects: project("Proj").projects}, {tasks: [], projects: pair.tasks},
            {...pair, folders: [{}]}, {...pair, tags: [{}]}, {...pair, allObjects: [{}, {}, {}]}]) {
        const { action, urls } = fixture()
        assert.equal(action.validate(selection), false)
        await action.run(selection)
        assert.deepEqual(urls, [])
    }
    const { action, urls } = fixture()
    assert.equal(action.validate(pair), true)
    pair.tasks.pop()
    pair.tasks.pop()
    await action.run(pair)
    assert.deepEqual(urls, [])
})

test("核实宿主集合与完整选择的标识，保持任务顺序，拒绝不一致和非法长度", async () => {
    const pair = tasks(["parent", "child"]).tasks
    const native = {tasks: {0: pair[0], 1: pair[1], length: 2}, projects: {length: 0},
                    allObjects: pair.slice().reverse(), tags: [], folders: []}
    const {action, urls} = fixture()
    assert.ok(action.validate(native))
    await action.run(native)
    assert.deepEqual(urls, ["paperisle://omnifocus/tasks/parent,child"])
    const invalid = [
        {...native, allObjects: [pair[0], pair[0]]},
        {...native, allObjects: [pair[0], choose("other").tasks[0]]},
        {...project("a"), allObjects: project("b").projects},
        {...native, allObjects: null}, {...native, tags: false},
        ...[-1, 0.5, "2", Infinity, Number.MAX_SAFE_INTEGER].map(length => ({...native, tasks: {...native.tasks, length}}))
    ]
    for (const selection of invalid) {
        assert.equal(action.validate(selection), false)
        await action.run(selection)
    }
    assert.equal(urls.length, 1)
})
test("3.0 文件夹与自定义透视只交付标识，多窗口拒绝", async () => {
    const folder = {tasks: [], projects: [], folders: choose("leaf").tasks}
    const blank = {tasks: [], projects: [], folders: [], allObjects: []}
    const win = {perspective: {identifier: "custom"}}
    const document = {windows: [win]}
    const {action, urls} = fixture(undefined, {document, Perspective:{Custom:{byIdentifier:id=>id==="custom"?win.perspective:null}}})
    await action.run(folder)
    await action.run(blank)
    document.windows.push(win)
    assert.equal(action.validate(blank), false)
    assert.equal(action.validate({...folder, tasks:choose("mixed").tasks}), false)
    assert.deepEqual(urls, ["paperisle://omnifocus/folder/leaf","paperisle://omnifocus/perspective/custom"])
})
test("3.0 导航菜单只接受白名单，取消或切换选择不发送", async () => {
    for (const code of ["task-note","focus-preview","gantt","project-note","workbench","cancel","complete","changed"]) {
        const selection = ["gantt","project-note","workbench"].includes(code) ? project("p") : choose("t")
        class Form {
            static Field = {Option: class {}}
            addField() {}
            async show() {
                if (code === "cancel") throw Error()
                if (code === "changed") selection.tasks = choose("new").tasks
                return {values:{destination:code === "changed" ? "task-note" : code}}
            }
        }
        const {action, urls} = fixture(undefined, {Form})
        await action.run(selection)
        if (["cancel","complete","changed"].includes(code)) assert.deepEqual(urls, [])
        else assert.deepEqual(urls, ["paperisle://omnifocus/" + code + "/" + (selection.projects.length?"p":"t")])
    }
})
