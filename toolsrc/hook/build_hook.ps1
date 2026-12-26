# build_hook.ps1 — 构建 NF分身多开补丁 (Xposed 模块 APK)
# 依赖：JDK(含 javac/keytool)、Android SDK build-tools 34 (d8/aapt/zipalign/apksigner)、platform android-34
# 注意：aapt.exe 对非 ASCII 路径支持不好，构建统一放在 ASCII 暂存目录 E:\_nf_stage_20261226\hookbuild，成品再拷回本目录。
$ErrorActionPreference = 'Stop'
$base = $PSScriptRoot
$jdk = 'D:\我的世界\Java\zulu21.40.17-ca-jdk21.0.6-win_x64\bin'
$bt = 'E:\工程\Ai工程\手机\手机-工具\android-sdk\build-tools\34.0.0'
$ajSrc = 'E:\工程\Ai工程\手机\手机-工具\android-sdk\platforms\android-34\android.jar'
$py = 'D:\RuanJian\Python\python.exe'
$stage = 'E:\_nf_stage_20261226\hookbuild'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage | Out-Null

# 0) 复制输入到 ASCII 暂存目录
Copy-Item "$base\AndroidManifest.xml" "$stage\AndroidManifest.xml"
Copy-Item "$base\res" "$stage\res" -Recurse
Copy-Item "$base\assets" "$stage\assets" -Recurse
Copy-Item "$base\stubs" "$stage\stubs" -Recurse
Copy-Item "$base\src" "$stage\src" -Recurse
Copy-Item $ajSrc "$stage\android.jar"
$aj = "$stage\android.jar"
New-Item -ItemType Directory -Force -Path "$stage\stubs_out", "$stage\classes", "$stage\dex" | Out-Null

# 1) 编译桩
$stubFiles = Get-ChildItem "$stage\stubs" -Recurse -Filter *.java | ForEach-Object { $_.FullName }
& "$jdk\javac.exe" -encoding UTF-8 -source 8 -target 8 -nowarn -Xlint:-options -d "$stage\stubs_out" @stubFiles
if ($LASTEXITCODE -ne 0) { throw 'stub javac failed' }

# 2) 编译 Hook 源码（只引用桩，不打进包）
& "$jdk\javac.exe" -encoding UTF-8 -source 8 -target 8 -nowarn -Xlint:-options -cp "$aj;$stage\stubs_out" -d "$stage\classes" "$stage\src\com\nf\appmgr\hook\HookEntry.java"
if ($LASTEXITCODE -ne 0) { throw 'hook javac failed' }

# 3) d8 -> classes.dex
$cls = Get-ChildItem "$stage\classes" -Recurse -Filter *.class | ForEach-Object { $_.FullName }
& "$bt\d8.bat" --min-api 26 --lib "$aj" --output "$stage\dex" @cls
if ($LASTEXITCODE -ne 0) { throw 'd8 failed' }

# 4) aapt 打基础 APK（manifest + res + assets）
& "$bt\aapt.exe" package -f -M "$stage\AndroidManifest.xml" -S "$stage\res" -A "$stage\assets" -I $aj -F "$stage\base.apk"
if ($LASTEXITCODE -ne 0) { throw 'aapt failed' }

# 5) 把 classes.dex 放进 APK 根
& $py -c "import zipfile; z=zipfile.ZipFile(r'$stage\base.apk','a',zipfile.ZIP_DEFLATED); z.write(r'$stage\dex\classes.dex','classes.dex'); z.close()"
if ($LASTEXITCODE -ne 0) { throw 'add dex failed' }

# 6) zipalign
& "$bt\zipalign.exe" -f -p 4 "$stage\base.apk" "$stage\aligned.apk"
if ($LASTEXITCODE -ne 0) { throw 'zipalign failed' }

# 7) keystore（首次生成，之后复用；放在 ASCII 暂存区外的固定位置）
$ks = Join-Path $base 'nfhook.keystore'
if (-not (Test-Path $ks)) {
  & "$jdk\keytool.exe" -genkeypair -keystore $ks -alias nfhook -keyalg RSA -keysize 2048 -validity 10000 -storepass nfhook123 -keypass nfhook123 -dname 'CN=NF Hook, OU=NF, O=NF, C=CN'
  if ($LASTEXITCODE -ne 0) { throw 'keytool failed' }
}

# 8) 签名
$outStage = "$stage\NFHook.apk"
& "$bt\apksigner.bat" sign --ks $ks --ks-key-alias nfhook --ks-pass pass:nfhook123 --key-pass pass:nfhook123 --out $outStage "$stage\aligned.apk"
if ($LASTEXITCODE -ne 0) { throw 'apksigner sign failed' }
& "$bt\apksigner.bat" verify --print-certs $outStage
if ($LASTEXITCODE -ne 0) { throw 'apksigner verify failed' }

$out = Join-Path $base 'NFHook.apk'
Copy-Item $outStage $out -Force
$fi = Get-Item $out
Write-Output ("OK {0} {1} bytes" -f $fi.FullName, $fi.Length)
Write-Output ("SHA256 " + (Get-FileHash $out -Algorithm SHA256).Hash.ToLower())