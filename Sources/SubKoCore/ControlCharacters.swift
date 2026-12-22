import Foundation

public extension String {
    /// 제어 문자(U+0000–U+001F, U+007F–U+009F)를 뺀 글. 탭은 공백으로 바꾼다.
    /// 영상·자막 파일에서 읽은 글을 터미널에 찍거나 자막에 넣기 전에 거친다.
    var withoutControlCharacters: String {
        var scalars = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if scalar == "\t" {
                scalars.append(" ")
            } else if scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}
