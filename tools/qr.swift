// Writes a QR code PNG for a string. Usage: swift qr.swift "<text>" out.png
import CoreImage
import AppKit
let args = CommandLine.arguments
let f = CIFilter(name: "CIQRCodeGenerator")!
f.setValue(Data(args[1].utf8), forKey: "inputMessage")
f.setValue("M", forKey: "inputCorrectionLevel")
let img = f.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
let rep = NSBitmapImageRep(ciImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
