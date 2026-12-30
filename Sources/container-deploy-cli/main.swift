// A tool for development: the functions of the app without its window
import DeployCore
import Foundation

let usage = "Usage: container-deploy-cli check|plan|deploy|update|rollback|start|stop|restart|status|logs|remove PROFILE.json\n"
let arguments = CommandLine.arguments
guard arguments.count == 3, let data = FileManager.default.contents(atPath: arguments[2]) else { FileHandle.standardError.write(Data(usage.utf8)); exit(2) }
let environment = ProcessInfo.processInfo.environment
func words(_ name: String) -> [String] { (environment[name] ?? "").split(separator: " ").map(String.init) }

var settings = Settings()
settings.dnsScript = environment["CD_DNS_SCRIPT"] ?? "Resources/ionos-dns.py"
settings.sshOptions = words("CD_SSH")
settings.certbotOptions = words("CD_CERTBOT")
settings.curlOptions = words("CD_CURL")
let password = environment["CD_PASSWORD"] ?? ""
var secrets: [String: String] = [:]
for (name, value) in environment where name.hasPrefix("CD_SECRET_") { secrets[String(name.dropFirst(10))] = value }

let deployer = Deployer(settings: settings) { event in
    switch event {
    case .step(let name): print("== \(name)")
    case .line(let line): print("   \(line)")
    }
}
do {
    let profile = try JSONDecoder().decode(Profile.self, from: data)
    switch arguments[1] {
    case "check": print(Check.problems(of: profile).joined(separator: "\n"))
    case "plan":
        let plan = try await deployer.plan(profile)
        print(plan.text, "\npassword needed: \(plan.needsPassword)")
    case "deploy": try await deployer.deploy(try await deployer.plan(profile), password: password, secrets: secrets)
    case "update": print("updated: \(try await deployer.update(profile, password: password))")
    case "rollback": try await deployer.rollBack(profile)
    case "status": for (_, status) in await deployer.status([profile]) { print(status, "\nupdate:", await deployer.imageUpdate(profile, status)) }
    case "start", "stop", "restart": try await deployer.control(profile, ControlAction(rawValue: arguments[1])!, password: password)
    case "logs": print(try await deployer.logs(profile, lines: 20))
    case "remove": print("kept: \(try await deployer.remove(profile, password: password, deleteDNS: false).joined(separator: ", "))")
    default: print(usage)
    }
} catch {
    print("Error: \(error.localizedDescription)")
    exit(1)
}
