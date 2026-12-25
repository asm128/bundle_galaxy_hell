[CmdletBinding()]
param(
    [Parameter(Mandatory=$true,Position=0)][string]$Folder,
    [ValidateSet('gpk','llc')][string]$Namespace='gpk',
    [string]$TypeHeader,
    [string]$MapFile = (Join-Path $PSScriptRoot 'primitive-type-renames.csv'),
    [switch]$Preview
)
$ErrorActionPreference = 'Stop'
$ns = $Namespace.ToLowerInvariant()
$prefix = '::' + $ns + '::'
$root = (Get-Item -LiteralPath $Folder).FullName
if (-not (Get-Item -LiteralPath $root).PSIsContainer) { throw 'Folder must be a directory.' }
# The map is complete and editable; no machine-specific absolute path is needed.
# When a caller provides a type header, independently verify its namespace.
if ($TypeHeader) {
    $header = Get-Item -LiteralPath $TypeHeader
    $h = [IO.File]::ReadAllText($header.FullName)
    if ($h -cnotmatch ('\bnamespace\s+'+$ns+'\b')) { throw 'TypeHeader does not declare the requested namespace.' }
}
# The editable CSV is the only source of replacement mappings.
$map = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
$composition = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$rows = @(Import-Csv -LiteralPath $MapFile)
if ($rows.Count -eq 0) { throw 'The mapping CSV has no rows.' }
foreach ($row in $rows) {
    $from = [string]$row.Old
    $to = [string]$row.$ns
    if (-not $from) { throw 'Each row must have an Old token.' }
    if (-not $to) { continue } # Blank cells intentionally disable that mapping.
    if ($from -cnotmatch '^[A-Za-z_][A-Za-z_0-9]*(?: [A-Za-z_][A-Za-z_0-9]*)*$') { throw "Invalid source token: $from" }
    if ($to -cnotmatch ('^::' + $ns + '::([A-Za-z_][A-Za-z_0-9]*)$')) { throw "Invalid destination: $to" }
    $alias = $Matches[1]
    if ($row.Kind -ceq 'NumericComposition') { [void]$composition.Add($from) }
    elseif ($TypeHeader -and $h -cnotmatch ('\b(?:tydf|typedef)\b[^\r\n;]*\b' + [regex]::Escape($alias) + '\b')) {
        throw "Alias $alias not found in selected primitive declarations."
    }
    $map.Add($from,$to)
}

# Tokenize source without touching comments, literals, raw literals or directives.
$lex = [regex]::new('(?m)(?<directive>^(?:\xEF\xBB\xBF)?[ \t]*\#(?:\\\r?\n|[^\r\n])*)|(?<trivia>//(?:\\\r?\n|[^\r\n])*|/\*[\s\S]*?\*/|\s+)|(?<literal>(?:u8|u|U|L)?R"(?<delimiter>[^ ()\\\r\n\t]{0,16})\([\s\S]*?\)\k<delimiter>"|(?:u8|u|U|L)?"(?:\\[\s\S]|[^"\\\r\n])*"|(?:u8|u|U|L)?''(?:\\[\s\S]|[^''\\\r\n])*'')|(?<id>[A-Za-z_][A-Za-z_0-9]*)|(?<punct>::|->|[^\r\n])')
$integerWords = @('int','short','long','signed','unsigned','unsd','char','double')
$cv = @('const','volatile','cnst','vltl','csvl')
$standard = @('size_t','int8_t','uint8_t','int16_t','uint16_t','int32_t','uint32_t','int64_t','uint64_t')
$leadKeywords = @('return','rtrn','const','volatile','cnst','vltl','csvl','typedef','tydf','using','usng','static','sttc','inline','inln','constexpr','cxpr','decltype','typename','tpnm','class','struct','stct','new','throw','case','extern','virtual','explicit','friend','mutable','auto','alignas','sizeof','alignof','operator','oper')
function Convert-Types([string]$text,[string]$sourceName) {
    $ts = @($lex.Matches($text) | Where-Object { -not $_.Groups['trivia'].Success })
    $edits = [Collections.Generic.List[object]]::new()
    for ($i=0; $i -lt $ts.Count; ++$i) {
        $t = $ts[$i]
        if ($t.Groups['directive'].Success) {
            # Compose actual macro replacement bodies, not directive syntax,
            # names, parameters, or keyword aliases such as #define unsd unsigned.
            if ($t.Value -cmatch '^(?<head>[ \t]*#\s*define[ \t]+[A-Za-z_][A-Za-z_0-9]*(?:\([^\r\n]*?\))?[ \t]+)(?<body>[\s\S]+)$') {
                $head=$Matches.head; $body=$Matches.body
                if ($body.Trim() -cnotmatch '^(?:unsigned|signed|long|short|int|char|float|double|bool)$') {
                    $r=Convert-Types $body $sourceName
                    if ($r.Edits.Count) {
                        $edits.Add([pscustomobject]@{Start=$t.Index;Length=$t.Length;Old=$t.Value;New=($head+$r.Text)})
                    }
                }
            }
            continue
        }
        if (-not $t.Groups['id'].Success) { continue }
        $word = $t.Value
        if (-not ($map.ContainsKey($word) -or $integerWords -ccontains $word)) { continue }
        $first = $i; $last = $i; $key = $word
        # A standard-qualified name replaces the entire std:: or ::std:: prefix.
        # Do not rewrite an unrelated namespace or member with a matching name.
        if ($i -ge 2 -and $ts[$i-1].Value -ceq '::' -and $ts[$i-2].Value -ceq $ns -and $composition.Contains($word)) {
            # Replace the composed type identifier and its existing qualifier
            # as a single span: no doubled namespace and no substring matching.
            $first=$i-2
            if ($first -gt 0 -and $ts[$first-1].Value -ceq '::') { --$first }
            $span=$text.Substring($ts[$first].Index,$t.Index-$ts[$first].Index)
            if ($span -cnotmatch ('^\s*(?:::)?\s*'+$ns+'\s*::\s*$')) { continue }
        } elseif ($i -gt 0 -and $ts[$i-1].Value -ceq '::') {
            if ($standard -cnotcontains $word) { continue }
            if ($i -ge 2 -and $ts[$i-2].Value -ceq 'std') {
                $first = $i-2
                if ($first -gt 0 -and $ts[$first-1].Value -ceq '::') { --$first }
            } else { $first = $i-1 }
            if ($first -gt 0) {
                $prev = $ts[$first-1]
                if (($prev.Groups['id'].Success -and $leadKeywords -cnotcontains $prev.Value) -or @('::','->','.','>',']',')') -ccontains $prev.Value) { continue }
                if (@('using','usng') -ccontains $prev.Value) { continue }
            }
            $between = $text.Substring($ts[$first].Index,$t.Index-$ts[$first].Index)
            if ($between -cnotmatch '^\s*(?:::)?\s*(?:std\s*::\s*)?$') { continue }
        } elseif ($i -gt 0 -and @('.','->') -ccontains $ts[$i-1].Value) { continue }
        if ($integerWords -ccontains $word) {
            # Treat a complete primitive-specifier sequence atomically.
            # Long/long double and any unsupported spelling stay unchanged.
            $j = $i+1
            while ($j -lt $ts.Count -and ($integerWords -ccontains $ts[$j].Value -or $cv -ccontains $ts[$j].Value)) {
                if ($integerWords -ccontains $ts[$j].Value) { $last = $j }
                ++$j
            }
            if ($last -gt $i) {
                $key = ($ts[$i..$last] | ForEach-Object Value) -join ' '
                $span = $text.Substring($t.Index,($ts[$last].Index+$ts[$last].Length)-$t.Index)
                if (($span -replace '\s+',' ') -cne $key) { $i=$last; continue }
            }
            $i = $last
        }
        if (-not $map.ContainsKey($key)) { continue }
        $start = $ts[$first].Index
        $length = $ts[$last].Index + $ts[$last].Length - $start
        $replacement=$map[$key]
        # Do not replace a compatibility typedef declarator by a qualified
        # name. Its already-declared canonical counterpart is the destination.
        if ($composition.Contains($key) -and $first -eq $last -and $last+1 -lt $ts.Count -and @(',',';') -ccontains $ts[$last+1].Value) {
            $lineStart=$text.LastIndexOf("`n",[Math]::Max(0,$start-1))
            $before=$text.Substring($lineStart+1,$start-($lineStart+1))
            if ($before -cmatch '\b(?:tydf|typedef)\s+[^;{}\r\n]*[>\w]\s+(?:[A-Za-z_]\w*\s*,\s*)*$') { continue }
        }
        # Native type declarations must retain their underlying spelling.
        # This protects a declaration, not its containing file.
        if ($sourceName -ceq ($ns+'_typeint.h') -and $first -gt 0 -and @('tydf','typedef') -ccontains $ts[$first-1].Value) { continue }
        # The SDK's debug header is included before typeint declarations.
        # Follow LLC's existing equivalent composition, without a typeint cycle.
        if ($sourceName -ceq ($ns+'_debug.h') -and $key -ceq 'size_t') { $replacement='decltype(sizeof(0))' }
        # Compose a qualified return type with a qualified member declarator.
        # C++ parses "namespace::alias ::namespace::member" as one scope chain.
        # The SDK already writes these definitions as "namespace::alias namespace::member".
        if ($last+3 -lt $ts.Count -and $ts[$last+1].Value -ceq '::' -and $ts[$last+2].Value -ceq $ns -and $ts[$last+3].Value -ceq '::') {
            $separator=$text.Substring($start+$length,$ts[$last+1].Index-($start+$length))
            if ($separator -cmatch '^[ \t]+$') {
                $replacement += $separator
                $length=$ts[$last+1].Index+$ts[$last+1].Length-$start
            }
        }
        $edits.Add([pscustomobject]@{ Start=$start; Length=$length; Old=$text.Substring($start,$length); New=$replacement })
    }
    $sb = [Text.StringBuilder]::new()
    $pos=0
    foreach ($e in $edits) {
        if ($e.Start -lt $pos) { throw 'Overlapping edits.' }
        [void]$sb.Append($text.Substring($pos,$e.Start-$pos))
        [void]$sb.Append($e.New)
        $pos=$e.Start+$e.Length
    }
    [void]$sb.Append($text.Substring($pos))
    return [pscustomobject]@{ Text=$sb.ToString(); Edits=$edits }
}

# Scan every .cpp and .h of the requested source tree. No SDK-header
# exclusions. Foreign dependencies with recognizable source provenance are
# reported rather than rewritten into C++ types (zlib and NuGet XAudio2).
function Source-Files([string]$dir) {
    foreach ($f in Get-ChildItem -LiteralPath $dir -Force) {
        if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-Warning "Not following linked path: $($f.FullName)"; continue }
        if ($f.PSIsContainer) {
            if ($f.Name -eq '.git') { continue }
            if (($f.Name -eq 'zlib' -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zlib.h')) -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zlib.c') -ErrorAction SilentlyContinue)) -or ($f.Name -like 'Microsoft.XAudio2.Redist.*' -and (Test-Path -LiteralPath (Join-Path $f.FullName 'build/native/include')))) {
                Write-Warning "External C/NuGet dependency, not user source: $($f.FullName)"; continue
            }
            # zlib's upstream C API is established by its zlib.h and zutil.c.
            if ($f.Name -eq 'zlib' -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zlib.h')) -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zutil.c'))) {
                Write-Warning "External zlib C dependency, not user source: $($f.FullName)"; continue
            }
            Source-Files $f.FullName
            continue
        }
        if ($f.Extension -in @('.h','.cpp')) { $f }
    }
}
# Lossless byte-to-text round trip: ASCII token edits do not re-encode existing bytes.
$encoding=[Text.Encoding]::GetEncoding(28591)
$work = [Collections.Generic.List[object]]::new()
$files=@(Source-Files $root)
$localHeaders=@($files | Where-Object Name -ceq ($ns+'_typeint.h'))
foreach ($f in $files) {
    $bytes=[IO.File]::ReadAllBytes($f.FullName)
    if ($bytes -contains [byte]0) { Write-Warning "Skipped binary/UTF-16: $($f.FullName)"; continue }
    $old=$encoding.GetString($bytes)
    $r=Convert-Types $old $f.Name
    if ($r.Edits.Count -eq 0) { continue }
    $relative=$f.FullName.Substring($root.Length).TrimStart('\','/')
    $work.Add([pscustomobject]@{ Path=$f.FullName; Relative=$relative; Bytes=$bytes; New=$encoding.GetBytes($r.Text); Edits=$r.Edits })
}
# Headers that previously directly imported native integer/size declarations
# and now use SDK aliases must import the actual SDK declarations as well.
# Resolve existing includes first, so an already composed header is untouched.
$idx=@{}
foreach($f in $files) {
    if(!$idx.ContainsKey($f.Name)){$idx[$f.Name]=[Collections.Generic.List[string]]::new()}
    $idx[$f.Name].Add($f.FullName)
}
$knownTypes=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach($hfile in $localHeaders){[void]$knownTypes.Add($hfile.FullName)}
$hasTypes=@{}
function Has-TypeInclude([string]$path,[Collections.Generic.HashSet[string]]$seen) {
    if($knownTypes.Contains($path) -or $hasTypes.ContainsKey($path)){return $true}
    if(!$seen.Add($path)){return $false}
    foreach($m in [regex]::Matches([IO.File]::ReadAllText($path),'(?m)^\s*#\s*include\s*["<]([^">]+)[">]')){
        $rel=$m.Groups[1].Value
        if([IO.Path]::GetFileName($rel) -ceq ($ns+'_typeint.h')){$hasTypes[$path]=$true;return $true}
        $child=[IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $path) $rel))
        if(!(Test-Path -LiteralPath $child -PathType Leaf)){
            $base=[IO.Path]::GetFileName($rel)
            if($idx.ContainsKey($base) -and $idx[$base].Count -eq 1){$child=$idx[$base][0]}else{continue}
        }
        if(Has-TypeInclude $child $seen){$hasTypes[$path]=$true;return $true}
    }
    return $false
}
foreach($w in $work) {
    if([IO.Path]::GetExtension($w.Path) -ne '.h' -or [IO.Path]::GetFileName($w.Path) -ceq ($ns+'_typeint.h')){continue}
    $text=$encoding.GetString($w.New)
    if($text -cnotmatch ('::'+$ns+'::')){continue}
    $inc=[regex]::Match($text,'(?m)^[ \t]*#\s*include\s*[<"](?:cstdint|cstddef|stdint\.h|stddef\.h)[>"][^\r\n]*(?:\r?\n|$)')
    if(!$inc.Success -or (Has-TypeInclude $w.Path ([Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)))){continue}
    $relativeHeader=if($localHeaders.Count -eq 1){[IO.Path]::GetRelativePath((Split-Path -Parent $w.Path),$localHeaders[0].FullName).Replace('\','/')}else{$ns+'_typeint.h'}
    $nl=if($text.Contains("`r`n")){"`r`n"}else{"`n"}
    $insertion='#include "'+$relativeHeader+'"'+$nl
    $pos=$inc.Index+$inc.Length
    if(!$inc.Value.EndsWith("`n")){$insertion=$nl+$insertion}
    $w.New=$encoding.GetBytes($text.Insert($pos,$insertion))
    $w.Edits.Add([pscustomobject]@{Start=$pos;Length=0;Old='';New=$insertion})
    "Composed declaration include: $($w.Relative)"
}
# Add the required declaration dependency only for a PCH-owned project whose
# own files actually contain edits. For a bundle, use its local SDK, not an
# absolute path to another checkout.
foreach($pch in $files | Where-Object Name -ceq 'pch.h') {
    $pchRoot=$pch.DirectoryName+'\'
    if (!@($work | Where-Object {$_.Path.StartsWith($pchRoot,[StringComparison]::OrdinalIgnoreCase)}).Count) { continue }
    if ($localHeaders.Count -ne 1) { Write-Warning "PCH requires SDK include verification: $($pch.FullName)"; continue }
    $bytes=[IO.File]::ReadAllBytes($pch.FullName)
    $entry=$work | Where-Object Path -eq $pch.FullName | Select-Object -First 1
    $text=if($entry){$encoding.GetString($entry.New)}else{$encoding.GetString($bytes)}
    if ($text -cmatch ('(?m)^\s*#\s*include\s*["<][^">]*'+$ns+'_typeint\.h[">]')) { continue }
    $relativeHeader=[IO.Path]::GetRelativePath($pch.DirectoryName,$localHeaders[0].FullName).Replace('\','/')
    $nl=if($text.Contains("`r`n")){"`r`n"}else{"`n"}
    $change=[pscustomobject]@{Start=$text.Length;Length=0;Old='';New=('#include "'+$relativeHeader+'"')}
    $new=$encoding.GetBytes($text.TrimEnd("`r","`n")+$nl+$change.New+$nl)
    if($entry){$entry.New=$new;$entry.Edits.Add($change)}else{
        $edits=[Collections.Generic.List[object]]::new();$edits.Add($change)
        $work.Add([pscustomobject]@{Path=$pch.FullName;Relative=$pch.FullName.Substring($root.Length).TrimStart('\','/');Bytes=$bytes;New=$new;Edits=$edits})
    }
}
if (-not $Preview) {
    # Refuse concurrent changes before making any edits.
    foreach ($w in $work) {
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($w.Path)) -cne [Convert]::ToBase64String($w.Bytes)) { throw "Source changed since scan: $($w.Path)" }
    }
    foreach ($w in $work) {
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($w.Path)) -cne [Convert]::ToBase64String($w.Bytes)) { throw "Source changed; stopped: $($w.Path)" }
        [IO.File]::WriteAllBytes($w.Path,$w.New)
    }
}
$changes=0; foreach ($w in $work) { $changes+=$w.Edits.Count; "{0}: {1}" -f $w.Relative,$w.Edits.Count }
"Files: $($work.Count); renames: $changes; source files modified: $(-not $Preview -and $work.Count -gt 0)"

