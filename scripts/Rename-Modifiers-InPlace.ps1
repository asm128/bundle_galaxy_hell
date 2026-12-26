[CmdletBinding()]
param(
    [Parameter(Mandatory=$true, Position=0)][string]$Folder,
    [ValidateSet('gpk','llc')][string]$Namespace='gpk',
    [string]$MapFile=(Join-Path $PSScriptRoot 'modifier-renames.csv'),
    [string[]]$IncludeRoot=@(),
    [switch]$Preview
)
$ErrorActionPreference='Stop'
$root=(Get-Item -LiteralPath $Folder).FullName
if(!(Get-Item -LiteralPath $root).PSIsContainer){throw 'Folder must be a directory.'}
$platformName=$Namespace+'_platform_globals.h'
$ordinal=[StringComparer]::Ordinal
$canon=[Collections.Generic.Dictionary[string,string]]::new($ordinal)
$expand=[Collections.Generic.Dictionary[string,string]]::new($ordinal)
$legacy=[Collections.Generic.Dictionary[string,string]]::new($ordinal)
$types=[Collections.Generic.Dictionary[string,string]]::new($ordinal)
$protectedMacros=[Collections.Generic.HashSet[string]]::new($ordinal)
foreach($row in Import-Csv -LiteralPath $MapFile){
    if(!$row.Old -or !$row.New){continue}
    if($row.New -cnotmatch '^[A-Za-z_]\w*$'){throw "Invalid destination: $($row.New)"}
    switch($row.Kind){
        'Modifier'{
            if($row.Old -cnotmatch '^(?:[A-Za-z_]\w*|\[\[nodiscard\]\])(?: (?:[A-Za-z_]\w*|\[\[nodiscard\]\]))*$'){throw "Invalid modifier: $($row.Old)"}
            $canon.Add($row.Old,$row.New);$expand.Add($row.New,$row.Old);[void]$protectedMacros.Add($row.New)
        }
        'Legacy'{$legacy.Add($row.Old,$row.New);[void]$protectedMacros.Add($row.Old)}
        'Type'{$types.Add($row.Old,$row.New)}
        default{throw "Unknown mapping kind: $($row.Kind)"}
    }
}
$atoms=[Collections.Generic.HashSet[string]]::new($ordinal)
foreach($key in $canon.Keys){foreach($word in ($key -split ' ')){[void]$atoms.Add($word)}}
foreach($old in $legacy.Keys){if(!$expand.ContainsKey($legacy[$old])){throw "Legacy target is not defined: $old"};$expand[$old]=$expand[$legacy[$old]]}
# Preserve source bytes, comments, literals and directive names; only code tokens
# and ordinary macro replacement bodies are renamed.
$lex=[regex]::new('(?m)(?<directive>^(?:\xEF\xBB\xBF)?[ \t]*\#(?:\\\r?\n|[^\r\n])*)|(?<trivia>//(?:\\\r?\n|[^\r\n])*|/\*[\s\S]*?\*/|\s+)|(?<literal>(?:u8|u|U|L)?R"(?<delimiter>[^ ()\\\r\n\t]{0,16})\([\s\S]*?\)\k<delimiter>"|(?:u8|u|U|L)?"(?:\\[\s\S]|[^"\\\r\n])*"|(?:u8|u|U|L)?''(?:\\[\s\S]|[^''\\\r\n])*'')|(?<attr>\[\[\s*nodiscard\s*\]\])|(?<id>[A-Za-z_][A-Za-z_0-9]*)|(?<punct>::|->|[^\r\n])')
function Get-Spelling($t){if($t.Groups['attr'].Success){return '[[nodiscard]]'};return $t.Value}
function Is-AliasDefinition($tokens,[int]$i){
    if($i -gt 0 -and $tokens[$i-1].Value -ceq '::'){return $false}
    if($i -gt 0 -and $i+1 -lt $tokens.Count -and $tokens[$i-1].Value -cin @('using','usng') -and $tokens[$i+1].Value -ceq '='){return $true}
    if($i+1 -ge $tokens.Count -or $tokens[$i+1].Value -cnotin @(';',',')){return $false}
    for($j=$i-1;$j -ge 0;$j--){
        $v=$tokens[$j].Value
        if($v -cin @(';','{','}','(',')') -or $tokens[$j].Groups['directive'].Success){break}
        if($v -cin @('typedef','tydf','tdcs','tdvl','tdcv')){return $true}
    }
    return $false
}
function Convert-Code([string]$text,$parameters=$null){
    $tokens=@($lex.Matches($text)|Where-Object {-not $_.Groups['trivia'].Success})
    $edits=[Collections.Generic.List[object]]::new()
    # Remove redundant old alias definitions in the same scope and conditional
    # branch when the canonical type already exists. Otherwise rename the
    # declaration itself, so the canonical type is still declared.
    $defs=[Collections.Generic.List[object]]::new()
    $braces=[Collections.Generic.Stack[int]]::new()
    $conds=[Collections.Generic.Stack[int]]::new()
    for($k=0;$k -lt $tokens.Count;$k++){
        $v=$tokens[$k].Value
        if($tokens[$k].Groups['directive'].Success){
            if($v -cmatch '^\s*#\s*(?:if|ifdef|ifndef)\b'){$conds.Push($k)}
            elseif($v -cmatch '^\s*#\s*(?:else|elif)\b' -and $conds.Count){[void]$conds.Pop();$conds.Push($k)}
            elseif($v -cmatch '^\s*#\s*endif\b' -and $conds.Count){[void]$conds.Pop()}
            continue
        }
        if($v -ceq '{'){$braces.Push($k);continue}
        if($v -ceq '}'){if($braces.Count){[void]$braces.Pop()};continue}
        if(($types.ContainsKey($v) -or $types.ContainsValue($v)) -and (Is-AliasDefinition $tokens $k)){
            $scope=if($braces.Count){$braces.Peek()}else{-1}
            $defs.Add([pscustomobject]@{Index=$k;Name=$v;Scope=("$scope/"+([string]::Join(',', $conds.ToArray())))})
        }
    }
    $removeRanges=@{}
    foreach($def in $defs){
        if(!$types.ContainsKey($def.Name)){continue}
        $target=$types[$def.Name]
        if(!@($defs|Where-Object {$_.Name -ceq $target -and $_.Scope -ceq $def.Scope}).Count){continue}
        $i0=$def.Index;$first=$i0;$last=$i0
        if($i0 -gt 0 -and $tokens[$i0-1].Value -cin @('using','usng')){
            $first=$i0-1
            while($last+1 -lt $tokens.Count -and $tokens[$last].Value -cne ';'){$last++}
            if($tokens[$last].Value -cne ';'){throw "Unterminated obsolete alias: $($def.Name)"}
        }elseif($i0 -gt 0 -and $tokens[$i0-1].Value -ceq ','){
            $first=$i0-1
        }elseif($i0+1 -lt $tokens.Count -and $tokens[$i0+1].Value -ceq ','){
            $last=$i0+1
        }else{
            while($first -gt 0 -and $tokens[$first].Value -cnotin @('typedef','tydf','tdcs','tdvl','tdcv')){$first--}
            if($tokens[$first].Value -cnotin @('typedef','tydf','tdcs','tdvl','tdcv') -or $i0+1 -ge $tokens.Count -or $tokens[$i0+1].Value -cne ';'){throw "Cannot identify obsolete alias declaration: $($def.Name)"}
            $last=$i0+1
        }
        $removeRanges[$first]=$last
    }
    for($i=0;$i -lt $tokens.Count;$i++){
        $t=$tokens[$i]
        if($removeRanges.ContainsKey($i)){
            $last=$removeRanges[$i]
            $edits.Add([pscustomobject]@{Start=$t.Index;Length=($tokens[$last].Index+$tokens[$last].Length-$t.Index);New='';Count=1})
            $i=$last
            continue
        }
        if($t.Groups['directive'].Success){
            if($t.Value -cmatch '^(?<head>(?:\xEF\xBB\xBF)?[ \t]*#\s*define[ \t]+(?<name>[A-Za-z_]\w*)(?<params>\([^\r\n]*?\))?[ \t]+)(?<body>[\s\S]+)$'){
                $head=$Matches.head;$name=$Matches.name;$body=$Matches.body;$params=[string]$Matches.params
                if(!$protectedMacros.Contains($name)){
                    $argsSet=[Collections.Generic.HashSet[string]]::new($ordinal)
                    foreach($arg in [regex]::Matches($params,'[A-Za-z_]\w*')){[void]$argsSet.Add($arg.Value)}
                    $r=Convert-Code $body $argsSet
                    if($r.Edits.Count){$edits.Add([pscustomobject]@{Start=$t.Index;Length=$t.Length;New=($head+$r.Text);Count=$r.Count})}
                }
            }
            continue
        }
        if(!$t.Groups['id'].Success -and !$t.Groups['attr'].Success){continue}
        $word=Get-Spelling $t
        if($parameters -and $parameters.Contains($word)){continue}
        if($types.ContainsKey($word)){
            $edits.Add([pscustomobject]@{Start=$t.Index;Length=$t.Length;New=$types[$word];Count=1})
            continue
        }
        # C++/CX contextual compound keywords are not ordinary declaration
        # specifiers: MSVC rejects ref clss even when clss expands to class.
        if($i -gt 0 -and $tokens[$i-1].Value -cin @('ref','value','interface') -and $word -cin @('class','clss','struct','stct')){
            $native=if($word -cin @('class','clss')){'class'}else{'struct'}
            if($word -cne $native){$edits.Add([pscustomobject]@{Start=$t.Index;Length=$t.Length;New=$native;Count=1})}
            continue
        }
        if(!$atoms.Contains($word) -and !$expand.ContainsKey($word)){continue}
        # Compose the longest defined sequence, also accepting existing short spellings.
        $parts=[Collections.Generic.List[string]]::new();$best=-1;$replacement=''
        for($j=$i;$j -lt $tokens.Count -and $j -lt $i+5;$j++){
            $q=$tokens[$j]
            if(!$q.Groups['id'].Success -and !$q.Groups['attr'].Success){break}
            if($j -gt $i){
                $prior=$tokens[$j-1];$gap=$text.Substring($prior.Index+$prior.Length,$q.Index-$prior.Index-$prior.Length)
                if($gap -cnotmatch '^[ \t]*$'){break}
            }
            $w=Get-Spelling $q
            if($parameters -and $parameters.Contains($w)){break}
            if($expand.ContainsKey($w)){$parts.Add($expand[$w])}
            elseif($atoms.Contains($w)){$parts.Add($w)}
            else{break}
            $key=[string]::Join(' ',$parts)
            if($canon.ContainsKey($key)){$best=$j;$replacement=$canon[$key]}
        }
        if($best -lt $i){continue}
        $end=$tokens[$best].Index+$tokens[$best].Length;$start=$t.Index
        $old=$text.Substring($start,$end-$start)
        if($replacement -cne $old){
            if($start -gt 0 -and $text[$start-1] -cmatch '[A-Za-z_0-9]'){$replacement=' '+$replacement}
            if($end -lt $text.Length -and $text[$end] -cmatch '[A-Za-z_0-9]'){$replacement+=' '}
            $edits.Add([pscustomobject]@{Start=$start;Length=$end-$start;New=$replacement;Count=1})
        }
        $i=$best
    }
    $sb=[Text.StringBuilder]::new();$pos=0;$count=0
    foreach($e in $edits){[void]$sb.Append($text.Substring($pos,$e.Start-$pos));[void]$sb.Append($e.New);$pos=$e.Start+$e.Length;$count+=$e.Count}
    [void]$sb.Append($text.Substring($pos))
    # Retire the old type name everywhere, including commented-out code
    # and diagnostic text. The modifier mappings still only operate on code.
    $converted=$sb.ToString()
    foreach($name in $types.Keys){
        $pattern='(?<![A-Za-z_0-9])'+[regex]::Escape($name)+'(?![A-Za-z_0-9])'
        $matchesLeft=[regex]::Matches($converted,$pattern)
        if($matchesLeft.Count){
            $converted=[regex]::Replace($converted,$pattern,$types[$name])
            $edits.Add([pscustomobject]@{Start=0;Length=0;New=$types[$name];Count=$matchesLeft.Count})
            $count+=$matchesLeft.Count
        }
    }
    return [pscustomobject]@{Text=$converted;Edits=$edits;Count=$count}
}
function Source-Files([string]$dir){
    foreach($f in Get-ChildItem -LiteralPath $dir -Force){
        if($f.Attributes -band [IO.FileAttributes]::ReparsePoint){Write-Warning "Linked path not followed: $($f.FullName)";continue}
        if($f.PSIsContainer){
            if($f.Name -eq '.git'){continue}
            if(($f.Name -eq 'zlib' -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zutil.c')) -and (Test-Path -LiteralPath (Join-Path $f.FullName 'zlib.h'))) -or ($f.Name -like 'Microsoft.XAudio2.Redist.*' -and (Test-Path -LiteralPath (Join-Path $f.FullName 'build/native/include')))){
                Write-Warning "External dependency, not user source: $($f.FullName)";continue
            }
            Source-Files $f.FullName
        }elseif($f.Extension -in @('.h','.cpp')){$f}
    }
}
$files=@(Source-Files $root)
$platforms=@($files|Where-Object Name -ceq $platformName)
$index=@{}
foreach($f in @($files)+@($IncludeRoot|ForEach-Object {Source-Files (Get-Item -LiteralPath $_).FullName})){if(!$index.ContainsKey($f.Name)){$index[$f.Name]=[Collections.Generic.List[string]]::new()};$index[$f.Name].Add($f.FullName)}
$hasPlatform=@{}
function Has-Platform([string]$path,[Collections.Generic.HashSet[string]]$seen){
    if([IO.Path]::GetFileName($path) -ceq $platformName -or $hasPlatform.ContainsKey($path)){return $true}
    if(!$seen.Add($path)){return $false}
    foreach($m in [regex]::Matches([IO.File]::ReadAllText($path),'(?m)^[ \t]*#\s*include\s*["<]([^">]+)[">]')){
        $rel=$m.Groups[1].Value;$name=[IO.Path]::GetFileName($rel)
        if($name -ceq $platformName){$hasPlatform[$path]=$true;return $true}
        $child=[IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $path) $rel))
        if(!(Test-Path -LiteralPath $child -PathType Leaf)){if($index.ContainsKey($name)-and $index[$name].Count -eq 1){$child=$index[$name][0]}else{continue}}
        if(Has-Platform $child $seen){$hasPlatform[$path]=$true;return $true}
    }
    return $false
}
$encoding=[Text.Encoding]::GetEncoding(28591)
$work=[Collections.Generic.List[object]]::new()
$crlf=[string][char]13+[char]10;$lf=[string][char]10
foreach($f in $files){
    $bytes=[IO.File]::ReadAllBytes($f.FullName)
    if($bytes -contains [byte]0){throw "Unsupported binary or UTF-16 source: $($f.FullName)"}
    $old=$encoding.GetString($bytes);$r=Convert-Code $old;$new=$r.Text
    $nl=if($old.Contains($crlf)){$crlf}else{$lf}
    $count=$r.Count
    # In older GPK snapshots the two LLC namespace aliases are absent. Copy
    # their existing LLC definitions, not an invented alias, only when enabled.
    if($f.Name -ceq $platformName -and ($canon.ContainsValue('nmsp') -or $canon.ContainsValue('usns'))){
        $defs=[Collections.Generic.List[string]]::new()
        if($new -cnotmatch '(?m)^[ \t]*#\s*define[ \t]+nmsp\b'){$defs.Add('#define nmsp namespace')}
        if($canon.ContainsValue('usns') -and $new -cnotmatch '(?m)^[ \t]*#\s*define[ \t]+usns\b'){$defs.Add('#define usns usng nmsp')}
        if($defs.Count){
            $anchor=[regex]::Match($new,'(?m)^[ \t]*#\s*define[ \t]+usng[ \t]+using[^\r\n]*(?:\r?\n|$)')
            if(!$anchor.Success){throw "Cannot locate the modifier definition block in $($f.FullName)"}
            $new=$new.Insert($anchor.Index+$anchor.Length,([string]::Join($nl,$defs)+$nl))
            $count+=$defs.Count
        }
    }
    if($count -eq 0){continue}
    # Compose the required macro dependency if the existing include graph
    # does not already provide the platform globals. A PCH include stays first.
    $usesModifier=$false
    foreach($e in $r.Edits){if($e.New -match '\b(?:tydf|cnst|vltl|nxpt|sttc|inln|cxpr|ndsc|rtrn|dflt|oper|sgnd|unsd|usng|nmsp|stct|clss|pblc|prtc|prvt|tdcs|tdvl|csvl|tdcv|csnx|stcs|stvl|stin|stxp|inxp|sinx|ndcs|ndst|ndin|ndsi|ndxp|ndsx|ndix|nsix|usns)\b'){$usesModifier=$true;break}}
    if($usesModifier -and $f.Name -cne $platformName -and !(Has-Platform $f.FullName ([Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)))){
        $incName=if($platforms.Count -eq 1){[IO.Path]::GetRelativePath($f.DirectoryName,$platforms[0].FullName).Replace('\','/')}else{$platformName}
        $pch=[regex]::Match($new,'(?m)^[ \t]*#\s*include[ \t]+"(?:pch|stdafx)\.h"[^\r\n]*(?:\r?\n|$)')
        $pos=if($pch.Success){$pch.Index+$pch.Length}elseif($new.StartsWith(([string][char]0xEF+[string][char]0xBB+[string][char]0xBF))){3}else{0}
        $line='#include "'+$incName+'"'+$nl
        $new=$new.Insert($pos,$line);$count++
    }
    $work.Add([pscustomobject]@{Path=$f.FullName;Relative=$f.FullName.Substring($root.Length).TrimStart('\','/');Bytes=$bytes;New=$encoding.GetBytes($new);Count=$count})
}
if(!$Preview){
    foreach($w in $work){if([Convert]::ToBase64String([IO.File]::ReadAllBytes($w.Path)) -cne [Convert]::ToBase64String($w.Bytes)){throw "Source changed during scan: $($w.Path)"}}
    foreach($w in $work){if([Convert]::ToBase64String([IO.File]::ReadAllBytes($w.Path)) -cne [Convert]::ToBase64String($w.Bytes)){throw "Source changed; stopped: $($w.Path)"};[IO.File]::WriteAllBytes($w.Path,$w.New)}
}
$total=0
foreach($w in $work){$total+=$w.Count;"$($w.Relative): $($w.Count)"}
"Files scanned: $($files.Count); files changed: $($work.Count); edits: $total; source files modified: $(!$Preview -and $work.Count -gt 0)"
