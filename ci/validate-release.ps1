param([Parameter(Mandatory)][ValidateSet('download','test','publish')][string]$Phase)
$ErrorActionPreference = 'Stop'
$repo = $env:GITHUB_REPOSITORY
$allowed = @{
 'rodrigoalgeri/AlgeADManager-Releases' = 'ad'
 'rodrigoalgeri/AlgeDownloadManager-Releases' = 'adm'
 'rodrigoalgeri/AlgeCopyPro-releases' = 'copy'
}
if (!$allowed.ContainsKey($repo) -or $env:GITHUB_REF -ne 'refs/heads/main' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Ambiente de publicação não autorizado.' }
$project = $allowed[$repo]
$work = Join-Path $env:RUNNER_TEMP 'AlgeriTecCandidate'
$root = Join-Path $work 'payload'
$request = Get-Content 'ci/request.json' -Raw | ConvertFrom-Json
if ($request.project -ne $project -or $request.tag -notmatch '^ci-candidate-[0-9]+-[0-9]+$' -or "$($request.releaseId)" -notmatch '^[0-9]+$' -or $request.sha256 -notmatch '^[a-f0-9]{64}$') { throw 'Solicitação de homologação inválida.' }
function Api([string[]]$ArgsList) {
 $json = & gh api @ArgsList
 if ($LASTEXITCODE -ne 0) { throw 'Falha na API do canal oficial.' }
 return ($json | ConvertFrom-Json)
}
function Hash([string]$file) { return (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() }
function Check-Manifest {
 $manifestPath = Join-Path $root 'manifest.json'
 $pinned = Join-Path $work 'manifest.sha256'
 if (Test-Path -LiteralPath $pinned) {
  if ((Hash $manifestPath) -ne (Get-Content $pinned -Raw).Trim()) { throw 'Manifesto alterado após download.' }
 }
 $m = Get-Content $manifestPath -Raw | ConvertFrom-Json
 if ($m.project -ne $project -or $m.tag -ne $request.officialTag -or !$m.title -or !$m.assets) { throw 'Manifesto candidato inconsistente.' }
 switch ($project) {
  'ad' {
   if ($m.tag -notmatch '^build-(\d{8}\.\d{2})$') { throw 'Tag AD inválida.' }
   $build = $Matches[1]
   $safeBuild = [regex]::Escape($build)
   $prefix = "^AlgeADManager-1\.0\.1-$safeBuild"
   $patterns = @("$prefix-x64\.msi$", "$prefix-Portable-x64\.zip$", "$prefix-Portable-x64\.exe$", "$prefix-Setup-x64\.exe$", "^AlgeADManager-Base-$safeBuild-[a-f0-9]{64}\.json$", '^SHA256SUMS\.txt$')
  }
  'adm' {
   if ($m.tag -notmatch '^v(\d+\.\d+\.\d+)$') { throw 'Tag ADM inválida.' }
   $v = [regex]::Escape($Matches[1])
   $patterns = @("^AlgeDownloadManager-$v-Setup-x64\.exe$")
  }
  'copy' {
   if ($m.tag -notmatch '^v(\d+\.\d+\.\d+)$') { throw 'Tag AlgeCopy inválida.' }
   $v = [regex]::Escape($Matches[1])
   $patterns = @("^AlgeCopyPro-$v-Windows-x64-Setup\.exe$","^AlgeCopyPro-$v-Windows-x64-Setup\.exe\.sig$","^AlgeCopyPro-$v-Windows-x64-Setup\.exe\.sha256$")
  }
 }
 $assets = @($m.assets)
 if ($assets.Count -ne $patterns.Count) { throw 'Quantidade de arquivos públicos inesperada.' }
 foreach ($pattern in $patterns) {
  if (@($assets | Where-Object { $_.name -match $pattern }).Count -ne 1) { throw 'Arquivo oficial obrigatório ausente.' }
 }
 $files = @(Get-ChildItem -LiteralPath (Join-Path $root 'publish') -File)
 if ($files.Count -ne $assets.Count) { throw 'Arquivos públicos inesperados.' }
 foreach ($a in $assets) {
  if ($a.name -notmatch '^[A-Za-z0-9._-]+$' -or $a.sha256 -notmatch '^[a-f0-9]{64}$') { throw 'Metadados do arquivo inválidos.' }
  $f = Join-Path (Join-Path $root 'publish') $a.name
  if (!(Test-Path -LiteralPath $f -PathType Leaf) -or (Get-Item -LiteralPath $f).Length -ne $a.size -or (Hash $f) -ne $a.sha256) { throw 'Arquivo candidato alterado.' }
 }
 if ($project -eq 'copy') {
  $latestPath = Join-Path $root 'latest.json'
  $latestPin = Join-Path $work 'latest.sha256'
  if (Test-Path -LiteralPath $latestPin) {
   if ((Hash $latestPath) -ne (Get-Content $latestPin -Raw).Trim()) { throw 'Manifesto de atualização alterado após download.' }
  }
  $latest = Get-Content $latestPath -Raw | ConvertFrom-Json
  $v = $m.tag.Substring(1)
  $exe = "AlgeCopyPro-$v-Windows-x64-Setup.exe"
  $sig = (Get-Content (Join-Path (Join-Path $root 'publish') "$exe.sig") -Raw).Trim()
  if ($latest.version -ne $v -or $latest.platforms.'windows-x86_64'.signature.Trim() -ne $sig -or $latest.platforms.'windows-x86_64'.url -ne "https://github.com/$repo/releases/download/$($m.tag)/$exe") { throw 'Manifesto de atualização inválido.' }
 }
 return $m
}
function Releases { return @(Api @("repos/$repo/releases?per_page=100")) }
function Find-Release([string]$tag) { return @(Releases | Where-Object { $_.tag_name -eq $tag }) }
function Verify-Assets($release,$manifest) {
 if ($release.tag_name -ne $manifest.tag -or @($release.assets).Count -ne @($manifest.assets).Count) { throw 'Release remota inconsistente.' }
 foreach ($a in $manifest.assets) {
  $found = @($release.assets | Where-Object { $_.name -eq $a.name -and $_.state -eq 'uploaded' })
  if ($found.Count -ne 1 -or $found[0].size -ne $a.size -or $found[0].digest -ne "sha256:$($a.sha256)") { throw 'Digest remoto divergente; publicação bloqueada.' }
 }
}
function Update-Json([string]$path,[string]$json) {
 $current = Api @("repos/$repo/contents/$($path)?ref=main")
 $payload = @{message="Atualizar canal oficial após homologação";branch='main';sha=$current.sha;content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))}
 $file = Join-Path $work 'json-update.json'
 $payload | ConvertTo-Json -Compress | Set-Content -LiteralPath $file -Encoding utf8NoBOM
 & gh api --method PUT "repos/$repo/contents/$path" --input $file --silent
 if ($LASTEXITCODE -ne 0) { throw 'Falha ao atualizar manifesto público.' }
}
function Tag-Version([string]$tag) {
 if ($project -eq 'ad') {
  if ($tag -notmatch '^build-(\d{8})\.(\d{2})$') { return $null }
  return [version]("$($Matches[1]).$($Matches[2])")
 }
 if ($tag -notmatch '^v(\d+\.\d+\.\d+)$') { return $null }
 return [version]$Matches[1]
}
switch ($Phase) {
 'download' {
  if (!$env:GH_TOKEN) { throw 'Credencial de leitura não disponível.' }
  $r = Api @("repos/$repo/releases/$($request.releaseId)")
  if (!$r.draft -or $r.tag_name -ne $request.tag -or @($r.assets).Count -ne 1) { throw 'O candidato deve ser um rascunho separado.' }
  $asset = $r.assets[0]
  if ($asset.name -ne 'candidate.zip' -or $asset.state -ne 'uploaded' -or $asset.digest -ne "sha256:$($request.sha256)") { throw 'Arquivo privado divergente.' }
  New-Item -ItemType Directory -Force $work | Out-Null
  $zip = Join-Path $work 'candidate.zip'
  Invoke-WebRequest -Uri "https://api.github.com/repos/$repo/releases/assets/$($asset.id)" -Headers @{Authorization="Bearer $env:GH_TOKEN";Accept='application/octet-stream';'X-GitHub-Api-Version'='2022-11-28'} -OutFile $zip
  if ((Hash $zip) -ne $request.sha256) { throw 'Checksum do candidato incorreto.' }
  Expand-Archive -LiteralPath $zip -DestinationPath $root
  Set-Content -LiteralPath (Join-Path $work 'manifest.sha256') -Value (Hash (Join-Path $root 'manifest.json')) -Encoding ascii
  if ($project -eq 'copy') { Set-Content -LiteralPath (Join-Path $work 'latest.sha256') -Value (Hash (Join-Path $root 'latest.json')) -Encoding ascii }
  $m = Check-Manifest
  if (!(Test-Path -LiteralPath (Join-Path $root 'test/validate.ps1') -PathType Leaf)) { throw 'Validação obrigatória ausente.' }
  Write-Host "Candidato $($m.tag) recebido em rascunho; integridade conferida."
 }
 'test' {
  if ($env:GH_TOKEN) { throw 'O teste não deve receber credenciais de publicação.' }
  $m = Check-Manifest
  $log = Join-Path $work 'validation.log'
  & pwsh -NoProfile -NonInteractive -File (Join-Path $root 'test/validate.ps1') *> $log
  $code = $LASTEXITCODE
  if ($code -ne 0) {
   # Do not print arbitrary test output/source in a public log.
   Write-Host "::error::A homologação Windows falhou (código $code). O candidato permanece privado."
   throw 'Validação obrigatória não aprovada.'
  }
  $null = Check-Manifest
  $v = $m.tag.Substring(1)
  $exe = "AlgeCopyPro-$v-Windows-x64-Setup.exe"
  & node ci/verify-copy-signature.mjs (Join-Path (Join-Path $root 'publish') $exe)
  if ($LASTEXITCODE -ne 0) { throw 'Assinatura do atualizador não corresponde à chave pública instalada.' }
  $baseline = Join-Path $work 'baseline.exe'
  Invoke-WebRequest -Uri 'https://github.com/rodrigoalgeri/AlgeCopyPro-releases/releases/download/v1.10.1/AlgeCopyPro-1.10.1-Windows-x64-Setup.exe' -OutFile $baseline
  if ((Hash $baseline) -ne 'e9fb61b2aa382e717375e222d0135036ea5124c261304fce70feba795fee5f4b') { throw 'Baseline de upgrade divergente.' }
  $install = Join-Path $work 'smoke-install'
  $candidate = Join-Path (Join-Path $root 'publish') $exe
  $p = Start-Process -FilePath $baseline -ArgumentList "/S /D=$install" -Wait -PassThru
  if ($p.ExitCode -ne 0 -or !(Test-Path (Join-Path $install 'algecopypro.exe'))) { throw 'Instalação de referência falhou.' }
  $data = Join-Path $env:APPDATA 'com.rodrigoalgeri.algecopypro'
  New-Item -ItemType Directory -Force $data | Out-Null
  $marker = Join-Path $data 'ci-upgrade-preserve.txt'
  Set-Content -LiteralPath $marker -Value 'preserve' -Encoding ascii
  $p = Start-Process -FilePath $candidate -ArgumentList "/S /D=$install" -Wait -PassThru
  if ($p.ExitCode -ne 0 -or !(Test-Path (Join-Path $install 'algecopypro.exe')) -or !(Test-Path $marker)) { throw 'Upgrade NSIS falhou ou não preservou dados.' }
  if ((Get-Content $marker -Raw).Trim() -ne 'preserve') { throw 'Dados alterados no upgrade.' }
  Write-Host 'PASS: assinatura original, instalação e upgrade NSIS.'
  Set-Content -LiteralPath (Join-Path $work 'passed.txt') -Value $request.sha256 -Encoding ascii
  Write-Host "PASS: homologação Windows de $($m.tag)."
 }
 'publish' {
  if (!$env:GH_TOKEN -or !(Test-Path (Join-Path $work 'passed.txt')) -or (Get-Content (Join-Path $work 'passed.txt') -Raw).Trim() -ne $request.sha256) { throw 'Publicação sem validação proibida.' }
  $m = Check-Manifest
  $targetVersion = Tag-Version $m.tag
  if ($null -eq $targetVersion) { throw 'Versão oficial inválida.' }
  foreach ($r in @(Releases | Where-Object { !$_.draft })) {
   $publishedVersion = Tag-Version $r.tag_name
   if ($null -ne $publishedVersion -and $publishedVersion -gt $targetVersion) { throw 'Uma versão superior já está publicada; não fazer downgrade.' }
  }
  $existing = @(Find-Release $m.tag)
  if ($existing.Count -gt 1) { throw 'Mais de uma release oficial com esta tag.' }
  if (!$existing.Count) {
   $files = @($m.assets | ForEach-Object { Join-Path (Join-Path $root 'publish') $_.name })
   $notes = Join-Path $root 'notes.md'
   $args = @('release','create',$m.tag) + $files + @('--repo',$repo,'--draft','--target','main','--title',$m.title,'--notes-file',$notes)
   if ($m.prerelease) { $args += @('--prerelease','--latest=false') }
   & gh @args
   if ($LASTEXITCODE -ne 0) { throw 'Falha ao criar release oficial.' }
   $existing = @(Find-Release $m.tag)
  }
  if ($existing.Count -ne 1) { throw 'Release oficial não encontrada.' }
  $official = $existing[0]
  Verify-Assets $official $m
  if ($official.draft) {
   $official = Api @('--method','PATCH',"repos/$repo/releases/$($official.id)",'-F','draft=false')
  }
  if ($official.draft) { throw 'Release não publicada.' }
  Verify-Assets $official $m
  if ($project -eq 'copy') {
   $json = Get-Content (Join-Path $root 'latest.json') -Raw
   $latest = $json | ConvertFrom-Json
   $v = $m.tag.Substring(1)
   $exe = "AlgeCopyPro-$v-Windows-x64-Setup.exe"
   $sig = (Get-Content (Join-Path (Join-Path $root 'publish') "$exe.sig") -Raw).Trim()
   if ($latest.version -ne $v -or $latest.platforms.'windows-x86_64'.signature.Trim() -ne $sig -or $latest.platforms.'windows-x86_64'.url -ne "https://github.com/$repo/releases/download/$($m.tag)/$exe") { throw 'Manifesto de atualização inválido.' }
   Update-Json 'latest.json' $json
  }
  if ($project -eq 'ad') {
   $catalog = @(Releases | Where-Object { !$_.draft -and $_.tag_name -match '^build-\d{8}\.\d{2,4}$' } | ForEach-Object {
    $r = $_
    $assets = @($r.assets | Where-Object { $_.name -match '\.(msi|zip)$' -and $_.state -eq 'uploaded' -and $_.digest -match '^sha256:[a-f0-9]{64}$' } | Select-Object id,name,size,state,digest)
    if ($assets.Count) { @{draft=$false;tag_name=$r.tag_name;published_at=$r.published_at;body=$r.body;assets=$assets} }
   })
   if (!($catalog | Where-Object { $_.tag_name -eq $m.tag })) { throw 'Catálogo AD sem a versão aprovada.' }
   Update-Json 'update-catalog.json' (ConvertTo-Json -InputObject $catalog -Depth 9 -Compress)
  }
  # Only delete the separate staging draft after the updater's channel is complete.
  $stage = Api @("repos/$repo/releases/$($request.releaseId)")
  if ($stage.draft -and $stage.tag_name -eq $request.tag) {
   & gh api --method DELETE "repos/$repo/releases/$($stage.id)" --silent
   if ($LASTEXITCODE -ne 0) { Write-Warning 'Rascunho de homologação não removido; release oficial já concluída.' }
  }
  "Versão oficial publicada após homologação: $($m.tag)" >> $env:GITHUB_STEP_SUMMARY
  Write-Host "Canal oficial: https://github.com/$repo/releases/tag/$($m.tag)"
 }
}
