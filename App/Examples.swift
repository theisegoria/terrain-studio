import SwiftUI

extension StudioExample {
    /// project.yml copies these files into the app.
    @MainActor static let all = [
        StudioExample(file:"Caldera",title:"Caldera"),
        StudioExample(file:"Canyon",title:"Terraced canyon"),
        StudioExample(file:"Glade",title:"Protected glade"),
        StudioExample(file:"StillPool",title:"Still pool")
    ]
}
