// Run the shipped action with an in-memory Omni Automation host and synthetic tasks.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { runInNewContext } from "node:vm"
import { test } from "node:test"

const plist = fileURLToPath(new URL("../Config/Info.plist", import.meta.url))
const manifest = JSON.parse(execFileSync("/usr/bin/plutil", ["-extract", "PaperIsleOmniTimer", "json", "-o", "-", plist]))
assert.match(manifest.file, /^[\p{L}\p{N}_-]+\.omnifocusjs$/u)
const source = readFileSync(new URL("../Resources/" + manifest.file, import.meta.url), "utf8")
assert.equal(createHash("sha256").update(source).digest("hex"), manifest.sha256)
const sample = { name: "模拟任务", id: { primaryKey: "sample" } }
const minute = 60000

function fixture(initial = null) {
    let raw = initial, instant = Date.UTC(2026, 1, 1), writes = 0
    const notices = [], logs = []
    async function run(task, op, beforeConfirm = () => {}) {
        const context = {
            Date: class extends Date { static now() { return instant } },
            console: { log(value) { logs.push(value) } },
            PlugIn: { Action: class { constructor(run) { this.run = run } } },
            Preferences: class {
                constructor(id) { assert.equal(id, manifest.identifier) }
                read() { return raw }
                write(key, value) { raw = value; writes++ }
            },
            Alert: class {
                constructor(title, body) { notices.push({ title, body }) }
                addOption() {}
                async show() { return 0 }
            },
            Form: class {
                static Field = { Option: class {
                    constructor(key, label, codes) { this.key = key; this.codes = codes }
                } }
                addField(field) { this.field = field }
                async show() {
                    beforeConfirm(this.field.codes, value => { raw = value })
                    if (op === null) throw { causedByUserCancelling: true }
                    return { values: { [this.field.key]: op } }
                }
            }
        }
        const action = runInNewContext(source, context, { timeout: 1000 })
        await action.run({ tasks: task ? [task] : [] })
    }
    return {
        run, notices, logs,
        tick() { instant += minute },
        get raw() { return raw },
        get writes() { return writes }
    }
}

test("暂停保存独立时段，重开后保留暂停状态和明确提示", async () => {
    const host = fixture()
    await host.run(sample, "start")
    host.tick()
    await host.run(null, "pause")
    const book = JSON.parse(host.raw)
    assert.equal(book.paused.taskId, sample.id.primaryKey)
    assert.equal(book.entries[0].end - book.entries[0].start, minute)
    assert.match(host.notices.at(-1).body, /继续计时/)
    assert.doesNotMatch(host.notices.at(-1).body, /undefined/)
    assert.ok(host.logs.every(value => !value.includes(sample.name)))
})

test("继承完成和选择后才完成的任务禁止开始计时", async () => {
    for (const field of ["effectiveCompletionDate", "effectiveCompletedDate"]) {
        const host = fixture(), row = { ...sample, [field]: new Date() }
        let options
        await host.run(row, null, codes => { options = codes })
        assert.ok(options.includes("manual") && !options.includes("start"))
        row[field] = null
        await host.run(row, "start", () => { row[field] = new Date() })
        assert.equal(host.writes, 0)
        assert.match(host.notices.at(-1).body, /已完成/)
    }
})

test("损坏的偏好与过期对话框不写入账本", async () => {
    const damaged = fixture("{")
    await damaged.run(sample, "start")
    assert.equal(damaged.raw, "{")
    assert.match(damaged.notices.at(-1).body, /格式异常/)
    const stale = fixture()
    await stale.run(sample, "start", (_, change) => change("newer"))
    assert.equal(stale.raw, "newer")
    assert.match(stale.notices.at(-1).body, /已更新/)
})
