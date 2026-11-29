require 'json'

package = JSON.parse(File.read(File.join(__dir__, 'package.json')))

Pod::Spec.new do |s|
  s.name = 'DayTranscriptNative'
  s.version = package['version']
  s.summary = package['description']
  s.license = package['license']
  s.homepage = 'https://theammoniafiles.com'
  s.author = package['author']
  s.source = { :git => 'https://github.com/theammoniafiles/ios-apps.git', :tag => package['name'] + '@' + package['version'] }
  s.source_files = 'ios/Sources/DayTranscriptNative/**/*.{swift,h,m,c,cc,mm,cpp}'
  s.ios.deployment_target = '15.0'
  s.dependency 'Capacitor'
  s.swift_version = '5.1'
end
