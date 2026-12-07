# Tamaños del código: informa de lo que supera el estándar común. No bloquea: este test siempre pasa.
# Ficheros .ps1 y .psm1 (código y pruebas): aviso desde 400 líneas, tope 600.
# Funciones del código (no las de las pruebas): aviso desde 100 líneas, tope 150.
# Se cuentan las líneas totales del fichero. Una función se mide desde su palabra `function` hasta su llave de cierre.
# Lo que supera el tope sale como aviso en el registro del CI y en el resumen del trabajo: son requisitos para futuras versiones.

Describe 'Tamaños del código (no bloqueante)' {
    BeforeAll {
        $script:avisoFichero = 400
        $script:topeFichero = 600
        $script:avisoFuncion = 100
        $script:topeFuncion = 150
        $dir = $PSScriptRoot
        while (-not (Test-Path -LiteralPath (Join-Path $dir 'build.ps1'))) {
            $padre = Split-Path -Parent $dir
            if ($padre -eq $dir) { throw 'No encuentro la raíz del repositorio (build.ps1).' }
            $dir = $padre
        }
        $script:raiz = $dir
    }

    It 'informa de los ficheros y funciones por encima de los topes' {
        $ficheros = @(Get-ChildItem -LiteralPath $script:raiz -Recurse -File -Include '*.ps1', '*.psm1' | ForEach-Object {
            [pscustomobject]@{ Ruta = $_.FullName; Rel = $_.FullName.Substring($script:raiz.Length + 1).Replace('\', '/') }
        } | Where-Object { $_.Rel -notmatch '^(\.git|output|test-results)/' })

        $hallazgos = [System.Collections.Generic.List[object]]::new()
        foreach ($f in $ficheros) {
            $lineas = [IO.File]::ReadAllLines($f.Ruta).Count
            if ($lineas -gt $script:avisoFichero) {
                $hallazgos.Add([pscustomobject]@{
                    Tipo = 'Fichero'; Elemento = $f.Rel; Medida = $lineas; Tope = $script:topeFichero
                    Archivo = $f.Rel; Linea = 1; Superado = ($lineas -gt $script:topeFichero)
                })
            }
            if ($f.Rel -like 'tests/*') { continue }
            $tok = $null; $err = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.Ruta, [ref]$tok, [ref]$err)
            $funciones = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
            foreach ($fn in $funciones) {
                $n = $fn.Extent.EndLineNumber - $fn.Extent.StartLineNumber + 1
                if ($n -gt $script:avisoFuncion) {
                    $hallazgos.Add([pscustomobject]@{
                        Tipo = 'Función'; Elemento = $fn.Name; Medida = $n; Tope = $script:topeFuncion
                        Archivo = $f.Rel; Linea = $fn.Extent.StartLineNumber; Superado = ($n -gt $script:topeFuncion)
                    })
                }
            }
        }

        $sup = @($hallazgos | Where-Object Superado)
        $avi = @($hallazgos | Where-Object { -not $_.Superado })
        if ($PSVersionTable.PSVersion -ge [version]'7.1') {
            foreach ($h in $sup) {
                Write-Host ('::warning file={0},line={1}::{2} {3}: {4} líneas (tope {5})' -f $h.Archivo, $h.Linea, $h.Tipo, $h.Elemento, $h.Medida, $h.Tope)
            }
        }

        function Frase([int]$n, [string]$uno, [string]$varios) { if ($n -eq 1) { "$n $uno" } else { "$n $varios" } }
        $resumen = @(
            '## Tamaños del código (no bloquea)'
            ''
            'Estos puntos son requisitos para futuras versiones. No bloquean el CI.'
            ''
            ('Por encima del tope: {0} y {1}.' -f (Frase @($sup | Where-Object Tipo -eq 'Fichero').Count 'fichero' 'ficheros'), (Frase @($sup | Where-Object Tipo -eq 'Función').Count 'función' 'funciones'))
            ('En aviso (sin superar el tope): {0} y {1}.' -f (Frase @($avi | Where-Object Tipo -eq 'Fichero').Count 'fichero' 'ficheros'), (Frase @($avi | Where-Object Tipo -eq 'Función').Count 'función' 'funciones'))
            ''
            '| Tipo | Elemento | Líneas | Tope | Estado | Dónde |'
            '|---|---|---|---|---|---|'
        )
        $resumen += @($hallazgos | Sort-Object { -$_.Medida } | ForEach-Object {
            '| {0} | {1} | {2} | {3} | {4} | {5} |' -f $_.Tipo, $_.Elemento, $_.Medida, $_.Tope, $(if ($_.Superado) { 'Por encima del tope' } else { 'Aviso' }), $_.Archivo
        })
        $resumen | ForEach-Object { Write-Host $_ }
        if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $resumen -Encoding utf8 }
        $hallazgos.Count | Should -BeGreaterOrEqual 0
    }
}
