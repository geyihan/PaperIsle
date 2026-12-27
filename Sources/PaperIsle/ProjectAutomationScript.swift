#if DEBUG
import Foundation
import IsleCore

extension ProjectAutomation {
    /// Passed as a constant function to the simulated environment. The
    /// project constructor and placement are intentionally unverified.
    static let expression = #"""
    function createProject(request) {
        const reject = () => JSON.stringify({rejected:true})
        const key = row => row === null ? null : row.id.primaryKey
        const normalized = text => text.trim().normalize("NFC").toLowerCase()
        const chain = request.folders, name = request.name
        if (!Array.isArray(chain) || !chain.length || chain.length >= \#(PlanPolicy.maxDepth) ||
            typeof name !== "string" || !name.length || name.trim() !== name ||
            typeof Project !== "function") return reject()
        const folders = flattenedFolders, projects = flattenedProjects
        if (folders.length !== request.folderCount || projects.length !== request.projectCount ||
            projects.length >= \#(OmniCatalog.maxProjects)) return reject()
        const seen = new Set()
        let destination = null
        for (const folder of folders) {
            const id = key(folder)
            if (!id || seen.has(id)) return reject()
            seen.add(id)
            if (id === chain[0].id) destination = folder
        }
        let node = destination
        for (const expected of chain) {
            if (!node || key(node) !== expected.id || node.name !== expected.name ||
                key(node.parent) !== (expected.parentID ?? null)) return reject()
            node = node.parent
        }
        if (node !== null) return reject()
        for (const project of projects) {
            if (key(project.parentFolder) === key(destination) &&
                normalized(project.name) === normalized(name)) return reject()
        }
        const created = new Project(name, destination)
        if (!created || created.name !== name || key(created.parentFolder) !== key(destination))
            return JSON.stringify({unknown:true})
        return JSON.stringify({id:key(created)})
    }
    """#
}
#endif
