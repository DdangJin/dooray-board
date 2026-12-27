import Darwin
import Foundation

@main
struct PNGPublicationFixture {
    static func main() throws {
        let output = CommandLine.arguments[1]
        let stop: PNGPublication.RenamePoint = CommandLine.arguments[2] == "prepared" ? .prepared : .published
        try PNGPublication.publishPNGs(named: ["first.png", "second.png"], to: output, afterRename: { name, point in
            if name == "first.png", point == stop { _exit(75) }
        }) { staging in
            for stem in ["first", "second"] {
                try staging.file("\(stem).png").write(Data("\(stem) render".utf8))
            }
        }
    }
}
