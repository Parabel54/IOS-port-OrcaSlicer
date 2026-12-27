import Foundation

@main
struct RecentFilePreviewSmoke {
    static func main() {
        func bytes(_ text: String) -> Data { Data(text.utf8) }
        let data = bytes("""
            <Relationships>
            <Relationship Target="/Metadata/test%20cover.png" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail"/>
            <Relationship Target="/Auxiliaries/main.jpg" Type="http://schemas.bambulab.com/package/2021/cover-thumbnail-middle"/>
            <Relationship Target="https://example.invalid/image.png" TargetMode="External" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail"/>
            </Relationships>
            """)
        let prefix = bytes("<model><metadata name='orca_published'>1</metadata><resources>")
        let metadata = Recent3MFMetadata(relationships: data, modelPrefix: prefix)
        precondition(metadata.published && metadata.cover == "Metadata/test cover.png" && metadata.middleCover == "Auxiliaries/main.jpg")
        for bad in ["../image.png", "//host/image.png", "local/../image.png", "local/%2e%2e/image.png",
                    "http://host/image.png", "local/x.svg", "local/x.png?thing", "local/x%00.png"] {
            precondition(Recent3MFMetadata.imageMember(bad) == nil)
        }
        let entity = bytes("<!DOCTYPE model [<!ENTITY status 'true'>]><model><metadata name='orca_published'>&status;</metadata></model>")
        precondition(!Recent3MFMetadata(relationships: nil, modelPrefix: entity).published)

        let gcode = RecentGCodeMetadata(bytes("""
            ; thumbnail begin 32x32 8
            ; eHl6
            ; MTIz
            ; thumbnail end
            ; thumbnail_JPG begin 40x40 4
            ; eHk=
            ; thumbnail_JPG end
            ; thumbnail begin 16x16 8
            ; eHl6
            ; thumbnail end
            ; total layers count = 123
            """))
        precondition(gcode.layers == 123 && gcode.images == [bytes("xyz123"), bytes("xy")])
        precondition(RecentGCodeMetadata(Data(repeating: 0, count: RecentGCodeMetadata.windowBytes + 1)).images.isEmpty)
        print("PASS: recent project XML and G-code thumbnail boundaries")
    }
}
