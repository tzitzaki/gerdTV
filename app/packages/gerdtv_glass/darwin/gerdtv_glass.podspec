# gerdTV's native glass (pubspec.yaml); one source for iOS and macOS.
Pod::Spec.new do |s|
  s.name             = 'gerdtv_glass'
  s.version          = '0.0.1'
  s.summary          = 'gerdTV: native Liquid Glass over and under the Flutter picture.'
  s.homepage         = 'https://github.com/tzitzaki/gerdTV'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = 'gerdTV'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.swift'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  s.ios.deployment_target = '26.0'
  s.osx.deployment_target = '26.0'
  s.swift_version    = '5.0'
end
