# Haydee — Arquitectura y Decisiones de Diseño

> **Motor y lector de PDF en Odin puro**, conforme a **ISO 32000-1** y estándares abiertos de códecs y tipografía, diseñado para competir en [**PDF Arena**](https://pdf-arena.com/) y aportar al mundo una herramienta de **accesibilidad universal e hiper-legibilidad de bajísima huella de memoria**.

---

## 1. Visión y Propósito Único

La mayoría de motores de PDF modernos caen en una de dos trampas:

1. **Obesidad estructural:** asumen máquinas con gigabytes libres, materializan árboles DOM completos, cachés de bitmaps sin cota o pilas de máscaras completas, y dejan atrás a dispositivos humildes, lectores *e-ink*, escuelas o entornos embebidos.
2. **Ceguera semántica:** tratan el PDF exclusivamente como tinta sobre un lienzo bidimensional y descartan la geometría de lectura en cuanto pintan el píxel. En el mundo real, más del 85 % de los documentos científicos, administrativos, médicos y educativos carecen de etiquetado accesible (`StructTreeRoot`), excluyendo a personas ciegas, con baja visión, daltonismo o dislexia.

### La propuesta diferencial de Haydee: **Dual-Sink Espacial-Semántico de Presupuesto Acotado**

Haydee unifica ambos problemas en **una sola arquitectura**:

* **Un único compilador en streaming de bandas/baldosas (*tiles*):** mientras interpreta el flujo de contenido PDF con memoria estrictamente acotada y aritmética `f64`, produce una representación intermedia compacta espacial (**Haydee IR**).
* **Dos modos sobre exactamente el mismo núcleo:**
  1. **Modo Competición (`haydee-arena`):** acopla únicamente el *sink* de rasterizado puro por bandas paralelas, con **cero sobrecarga** de memoria o CPU en análisis semántico, optimizado para los 6 ejes de PDF Arena (Monstruos, Interactividad, Estabilidad, Conformidad, Páginas Corrientes y PDFs Reales/Sorpresa).
  2. **Modo Mundo Real (`haydee`):** aprovecha el mismo recorrido único de texto, transformaciones `CTM × Tm`, colores y trazos vectoriales para habilitar:
     * **Reconstrucción Semántica Universal (ISO 32000-1 §14.7–14.8 + heurística espacial determinista):** respeta el `StructTreeRoot` si existe y, cuando no existe, reconstruye orden de lectura, columnas, tablas a partir de reglas vectoriales reales, encabezados y notas al pie exportables a **HTML5+ARIA, Markdown accesible y salida estructurada lista para TTS/Braille**.
     * **Lente Perceptual Adaptativo en tiempo real (espacio lineal / OKLab):** compensación de daltonismo (protanopia, deuteranopia, tritanopia), alto contraste WCAG AAA preservando fotografías, modo papel/*e-ink* y **reflow vectorial** para baja visión, todo sin re-parsear el documento ni duplicar framebuffers gigantes.
     * **Auditor de Salud y Accesibilidad PDF:** diagnóstico verificable de por qué un documento falla para humanos o máquinas (fuentes sin `ToUnicode`, texto convertido en curvas, ciclos estructurales, flujos corruptos o bombas de descompresión).

---

## 2. Objetivos Cuantificables y Restricciones

| Eje | Objetivo de diseño en Haydee | Referencia / Justificación |
| :--- | :--- | :--- |
| **Estándar base** | Cumplimiento estricto **ISO 32000-1** (PDF 1.7) + compatibilidad práctica de cifrado/estructuras PDF 2.0 habituales | Evaluado con `conforme.py`, `corrientes.py` y corpus reales/Common Crawl |
| **Memoria RAM** | Techo duro configurable; < 128 MB en lectura ordinaria, < 512 MB–1 GB incluso ante páginas gigapíxel o 1M páginas | PDF Arena corta a 24 GB; dispositivos modestos requieren < 256 MB |
| **Interactividad** | Apertura fría ≤ 80 ms, salto de página ≤ 16 ms, zoom 4000 px ≤ 50 ms, plano gigante (`abismo`) < 1 s | Listón máximo de puntuación en `medir/interactividad.py` |
| **Resiliencia** | **0** `SIGSEGV`, `SIGABRT`, `SIGBUS`, fugas de memoria o cuelgues infinitos; compilación limpia bajo ASan/MSan y fuzzing | Evaluado con `hostil.py` y mutaciones aleatorias |
| **Dependencias** | **Odin puro + `core:`** por defecto; cero MuPDF, cero PDFium, cero Poppler, cero FreeType, cero `libc` ajena salvo runtime OS | Regla del proyecto: evitar dependencias externas salvo complejidad extrema justificada |

---

## 3. Arquitectura General del Sistema

```mermaid
flowchart LR
    File["Archivo PDF (mmap / pread)"] --> Lexer["Parser Perezoso + XRef Dispersa"]
    Lexer --> Guard["Guardián de Presupuestos y Ciclos"]
    Guard --> Stream["Decodificador Streaming (Flate / JPEG / CCITT / JBIG2 / JPX)"]
    Stream --> Compiler["Compilador de Contenido -> Haydee Tile IR"]
    Compiler --> Raster["Rasterizador Analítico por Bandas (SIMD + Hilos)"]
    Compiler --> Semantic["Sink Semántico Accesible (Solo modo lector)"]
    Raster --> Perceptual["Lente Perceptual OKLab (Opcional en visor)"]
    Raster --> PPM["Salida PPM + JSONL (haydee-arena)"]
    Semantic --> Access["HTML5+ARIA / Markdown / Auditoría"]
```

La arquitectura separa de forma estricta **cinco capas sin estado global compartido**:

1. **Capa de E/S y Modelo de Objetos (`pdf/io`, `pdf/parser`, `pdf/xref`, `pdf/crypt`):** acceso perezoso al archivo mediante `core:mem/virtual.map_file` (con respaldo `pread` por ventanas cuando se quiera limitar aún más el espacio mapeado o en archivos anómalos), tabla `XRef` dispersa, soporte de `XRefStm` y `ObjStm`, descifrado y caché LRU acotada de objetos descomprimidos.
2. **Capa de Códecs Abiertos (`codec/`):** decodificadores por bloques/tiras con límite estricto de expansión.
3. **Capa de Gráficos, Color y Tipografía (`gfx/`, `font/`, `ps4/`):** pila de estado gráfico ISO 32000-1 en `f64`, compilador de funciones PostScript tipo 4, espacios de color + ICC, sombreados 1–7, transparencia y motor de fuentes OpenType/TrueType/CFF/Type1/Type3/CMap.
4. **Capa de Compilación Espacial y Rasterizado (`ir/`, `raster/`):** *Tile-Bucketed Display Ledger* con culling por caja transformada, recortes *lazy* por intervalos de fila y rasterizador analítico por área cubierta con `core:thread` y `core:simd`.
5. **Capa de Salida y Accesibilidad (`arena/`, `semantic/`, `perceptual/`):** adaptador oficial para `pdf-arena.com` (`haydee-arena`) y utilidades de accesibilidad/auditoría (`haydee`).

---

## 4. Decisiones de Diseño (ADRs)

### ADR-001 — Lenguaje Odin y Política Estricta de Dependencias

* **Decisión:** Implementar el motor íntegramente en **Odin** (`dev-2026-12` o superior), apoyándonos exclusivamente en su biblioteca estándar (`core:`) y evitando dependencias C/C++/Rust externas.
* **Qué aprovechamos directamente de Odin `core:` (verificado en toolchain local):**
  * Memoria y OS: `core:mem`, `core:mem/virtual` (`Arena`, `map_file`), `core:sys/posix`, `core:sys/darwin`.
  * Compresión base: `core:compress/deflate` y `core:compress/zlib` como base de `FlateDecode` (envueltos con presupuesto y streaming por bloques).
  * Imágenes JPEG y PPM: `core:image/jpeg` (ya incluye baseline, progresivo, 12-bit, lossless SOF3, codificación aritmética SOF9-11, jerárquico, CMYK/YCCK y acceso a coeficientes DCT) y `core:image/netpbm` para escritura/verificación rápida de PPM.
  * Criptografía: `core:crypto/aes`, `core:crypto/sha2`, `core:crypto/legacy/md5`, `core:crypto/legacy/sha1`.
  * Paralelismo y vectorización: `core:thread` (pool persistente entre páginas) y `core:simd` (`core:simd/arm` NEON en Apple Silicon, `core:simd/x86` AVX2 en x86-64).
* **Qué NO usamos de `vendor:` ni de terceros:**
  * No usamos MuPDF, PDFium, Poppler, FreeType, Cairo, Skia ni `stb_truetype` (nuestro motor de contornos tipográficos compartirá directamente el rasterizador analítico exacto de Haydee y ejecutará instrucciones TrueType + CFF).
* **Única excepción contemplada bajo criterio estricto ("solo si implementarlo nosotros es desproporcionado"):**
  * **JPEG 2000 Part 1 (`JPXDecode`, ISO/IEC 15444-1):** se diseñará un decodificador nativo en Odin por *tiles* (codestream + EBCOT + DWT 5-3/9-7). Si durante la fase de conformidad los casos extremos del estándar JPEG 2000 bloquearan el avance de todo el lector, se permitirá temporalmente enlazar `OpenJPEG` (BSD-2-Clause) detrás de una bandera de compilación aislada (`-define:HAYDEE_JPX_FALLBACK=true`), con el compromiso de retirarla al completar la implementación nativa en Odin.
  * **Tablas de datos abiertas (sin código ejecutable):** se incluirán únicamente archivos de datos con licencia permisiva (Adobe Glyph List, `zapfdingbats.txt`, CMaps predefinidos BSD-3-Clause de Adobe, y familias de sustitución abiertas como TeX Gyre / Liberation / Noto con su `NOTICE` correspondiente).

### ADR-002 — Disciplina de Memoria Acotada por 4 Arenas

* **Decisión:** Prohibir asignaciones dinámicas ad-hoc en el bucle caliente de rasterizado. Toda la vida de memoria se divide en **cuatro arenas con presupuesto explícito**:
  1. `Document_Index_Arena`: tabla `XRef` dispersa/paginada y metadatos mínimos del documento. Para un PDF de 1.000.000 de páginas (`singularidad_infinito.pdf`), **nunca** se carga el árbol entero al abrir: `/Count` y rutas del árbol `/Pages` se resuelven bajo demanda con una caché de ancestros de tamaño fijo (máx. 16 MB).
  2. `Session_Resource_Cache` (LRU con presupuesto en bytes, p. ej. 64–128 MB por defecto): almacena fuentes parseadas, tablas CMap, perfiles ICC, contornos de glifos frecuentes y Form XObjects pequeños compilados entre páginas de una misma sesión (crucial para `pergamino` y navegación interactiva).
  3. `Page_IR_Arena` (acotada por página, p. ej. 256 MB): guarda la IR compacta de la página activa. Si un *Content Stream* descomprimido supera un umbral (p. ej. 4 MB), entra en **modo Streaming por Trozos (*Chunked Execution*)** para no materializar flujos de cientos de megabytes en RAM.
  4. `Worker_Band_Arena` (una por hilo del pool, tamaño fijo ~2–4 MB en caché L2/L3): buffer de filas de la banda actual (p. ej. bandas de 16 o 32 píxeles de alto), tabla activa de aristas de la banda, acumulador de cobertura y pila de estado de recorte de la banda. Se resetea con `free_all` entre bandas en $O(1)$.
* **Impacto en imágenes gigantes (`gigapixel.pdf`):** una imagen XObject cuyo tamaño descomprimido supere un umbral (p. ej. > 16 MB) **nunca se expande entera a RGBA en RAM**. Se decodifica por tiras o bloques directamente hacia la resolución de destino proyectada por la `CTM`, manteniendo la huella de RAM en unos pocos megabytes incluso para imágenes de > $2^{31}$ píxeles (usando siempre índices `u64`/`i64`, nunca `i32` ni `int` truncado).

### ADR-003 — Parser Perezoso y Resiliencia Hostil (`estabilidad`)

* **Decisión:** Tratar toda entrada PDF como potencialmente hostil o corrupta desde el primer byte.
* **Mecanismos concretos:**
  * **Seguridad de memoria nativa en Odin:** mantener las comprobaciones de límites de *slices* activas en parser, VM y códecs; usar compilación con `-integer-division-by-zero:trap`, `-sanitize:address` y `-sanitize:memory` en el pipeline de pruebas.
  * **Detección de ciclos sin pila recursiva de sistema:** todos los recorridos de árbol (`/Pages`, `/Parent`, `/Prev`, `/XRefStm`, `Form XObjects`, `Pattern`, `SMask`, `Indexed`, `Type 3`, subrutinas `CFF/Type1`, `seac`) son **iterativos** con pila explícita acotada y conjunto de objetos visitados / algoritmo Liebre y Tortuga (Floyd) para detectar ciclos sin consumir RAM proporcional a profundidades absurdas (`arbol_hondo(50000)`).
  * **Aritmética verificada en `XRef` y dimensiones:** comprobación explícita de desbordamientos (`checked_add`, `checked_mul`) en `/Index`, `/W`, `/Length`, `/Width`, `/Height` y `/BitsPerComponent`. Cualquier desplazamiento negativo o fuera de archivo produce un rechazo limpio de la entrada o del objeto.
  * **Protección contra bombas de expansión y lexing infinito:** todo decodificador de stream recibe un objeto `Budget_Reader` con techo de bytes de salida (derivado de las dimensiones esperadas de imagen o del límite de página) y contador de tokens máximos. Los parsers de CMap, diccionarios y cadenas mantienen profundidad de pila acotada (nunca recursión por `{` o `[` para impedir desbordamientos de pila como `cmap_enorme`).
  * **Degradación limpia:** un error en un objeto o página devuelve un evento de error estructurado sin abortar el proceso ni filtrar memoria de sesiones anteriores.

### ADR-004 — Representación Intermedia Espacial por Bandas (`Tile-Bucketed IR`)

* **Decisión:** En vez de ejecutar pintura directa inmediata sobre un framebuffer gigante ni construir árboles de objetos dispersos con punteros, el intérprete de contenidos compila cada página a un **Ledger compacto de primitivas geométricas con *bounding box* en coordenadas de página (`f64`)**, distribuidas en cubos espaciales por bandas horizontales (*band buckets*) o baldosas.
* **Ventajas clave:**
  1. **Cero trabajo en regiones fuera de pantalla o fuera del clip:** cuando `haydee` renderiza con zoom o recorte, cada banda solo toca las primitivas cuyo `BBox` intersecta su rango vertical `[y0, y1]` y el recorte activo.
  2. **Paralelismo determinista sin bloqueos:** cada hilo toma bandas independientes del pool de `core:thread` y escribe en su propio segmento final del framebuffer de salida (o PPM en streaming), evitando *locks* y garantizando un resultado bit a bit idéntico independientemente del número de núcleos.
  3. **Base compartida para accesibilidad:** en modo lector, cada comando de texto o regla vectorial conserva un índice compacto a su entrada semántica (`glyph_run_id`, `font_id`, `mcid`), lo que permite extraer orden de lectura y estructura con coste marginal nulo en tiempo de diseño.

### ADR-005 — Precisión `f64` y Algoritmos Generales para Complejidad Extrema

Para evitar atajos específicos por fichero (prohibidos en `pdf-arena` y frágiles ante semillas aleatorias y transformaciones en variantes), Haydee resuelve la complejidad extrema con **métodos matemáticos generales válidos para cualquier PDF ISO 32000-1**:

1. **Coordenadas y matrices en doble precisión (`f64`) con origen relativo al *tile*:**
   * Todas las matrices (`CTM`, `Tm`, `PatternMatrix`, `ShadingMatrix`) y vértices de entrada se evalúan en `f64`. Antes de pasar coordenadas al rasterizador de banda/píxel, se traslada el origen al inicio de la banda local, preservando precisión submilimétrica incluso bajo `/UserUnit 75000` o zooms de $10^{20}$ (`abismo`, `babel`).
2. **Poda jerárquica exacta y convergencia de medida en patrones (`Form XObject` / `Tiling Pattern`):**
   * Antes de expandir cualquier `Form` o celda de patrón, se calcula la caja transformada frente al `Clip_BBox` activo: si no intersecta, **culling exacto en $O(1)$**.
   * Si un `Tiling Pattern` proyecta celdas con tamaño inferior al umbral subpíxel (p. ej. $< 0.25$ px de ancho y alto tras transformación, sin variación dependiente de fase macroscópica), su densidad de cobertura integrada por celda unidad converge matemáticamente a una constante colorimétrica (teniendo en cuenta transparencia y agujeros del propio patrón), evaluable de forma recursiva nivel por nivel y cacheable por patrón, evitando la explosión combinatoria $2^{42}$ en jerarquías profundas.
3. **Rasterizador Analítico por Área Cubierta + Resiliencia Subpíxel:**
   * **Cobertura exacta:** cálculo analítico de área por píxel (*exact analytic scanline coverage*) con soporte estricto de reglas **Non-Zero Winding (`f`, `F`)** y **Even-Odd (`f*`)**.
   * **Trazos de longitud cero (ISO 32000-1 §8.5.3.2):** cuando un subpath degenerado tiene longitud 0 y `line_cap == 1` (Round Cap), genera exactamente un disco de diámetro `line_width` (esencial para CAD/AutoCAD como `helipuerto`). Con `butt` (0) o `square` (2), se omite conforme a especificación.
   * **Guiones subpíxel extremos:** cuando el periodo transformado del patrón de guiones (`d`) cae por debajo de una fracción de píxel resoluble (p. ej. $< 0.05$ px), el trazo converge por integración de longitud de arco a su fracción lineal de tinta $\frac{\sum \text{on}}{\sum (\text{on} + \text{off})}$, evitando generar billones de segmentos individuales y preservando exactamente los gradientes de densidad (`guiones`).
   * **Paths densos con miles/millones de aristas superpuestas:** acumulación exacta en una banda mediante ordenación/fusión de segmentos por fila o supermuestreo determinista por subfilas cuando la densidad de cruces por píxel supera el umbral de exactitud analítica lineal, respetando la regla de relleno sin pintar dos veces la misma región en saturación simple ni colapsar en agujas finas (`ovillo`).
4. **Recortes encadenados sin `q`/`Q` (*Lazy Span-Clip Intersection*):**
   * Un operador `W` / `W*` **no asigna ni rasteriza una máscara bitmap completa**. Actualiza el `Clip_BBox` por intersección en $O(1)$ y añade el camino a la pila de recortes pendientes de la etapa gráfica actual.
   * La materialización ocurre **solo al pintar** y **por banda**: cada banda mantiene el recorte acumulado como una **lista compacta de intervalos horizontales cubiertos por fila (*RLE spans*)** con cobertura fraccional o supermuestreo por fila. Cuando un recorte sucesivo cae sobre la banda, se intersectan los intervalos activos con los del nuevo recorte en $O(\text{spans activos})$, permitiendo 100.000 recortes consecutivos (`cebolla`) en memoria $O(\text{ancho de fila})$ y sin recomputar todo el historial en cada relleno.

### ADR-006 — Compilador SSA y Ejecución Vectorial de Funciones PostScript Tipo 4 (ISO 32000-1 §7.10.5)

* **Decisión:** Construir un compilador propio en Odin de funciones PostScript tipo 4 con **arquitectura en 2 niveles**:
  * **Frontend estático completo:** soporte total de los operadores aritméticos, trigonométricos, lógicos, bit a bit, condicionales (`if`, `ifelse`) y de pila (`dup`, `exch`, `pop`, `index`, `roll`, `copy`) definidos en ISO 32000-1, con validación estricta de profundidad de pila y subdesbordamiento en análisis estático antes de ejecutar un solo píxel.
  * **Middle-end SSA + Optimización Algebraica:** convierte las operaciones de pila en un grafo/lista de instrucciones en registros SSA; realiza plegado de constantes, eliminación de `exch`/`dup`/`pop` redundantes, fusión de operaciones enteras tras `cvi` y simplificación aritmética preservando exactamente la semántica IEEE-754 / entera de la norma.
  * **Tier 1 (Por defecto — Portátil y Seguro): VM Vectorial SIMD en `core:simd`:** evalúa paquetes de 4 u 8 píxeles en paralelo (`f32x4` / `f64x2` / `i32x4`) sobre NEON o AVX2. Para la comprobación de bucles desenrollados sin bucles explícitos, nunca descarta bloques por muestreo de borde (lo cual rompería casos con trampas interiores como `firmamento`), sino que evalúa el dominio exacto por píxel o por detección exacta de punto fijo en cada píxel independiente.
  * **Tier 2 (Opcional para funciones gigantes > 8.000 ops): Backend Nativo AArch64 / x86-64 en Odin:** emite código máquina directo en memoria protegida (`MAP_JIT` en macOS / `mprotect` W^X en Linux) en ~500 líneas de Odin puro, **siempre verificado bit a bit con muestras de prueba frente a la VM de referencia antes de habilitarse**. Si alguna instrucción o plataforma no es elegible, revierte automáticamente a Tier 1.

### ADR-007 — Códecs Abiertos, Descompresión Paralela y Cifrado

| Estándar / Filtro | Implementación en Haydee | Optimización de Memoria y Velocidad |
| :--- | :--- | :--- |
| `ASCIIHexDecode`, `ASCII85Decode`, `RunLengthDecode` | **100 % Odin propio** | Decodificación en streaming sin buffers intermedios |
| `LZWDecode` (con `EarlyChange` 0/1 + predictores) | **100 % Odin propio** | Tabla fija de 4096 códigos, streaming |
| `FlateDecode` (RFC 1950/1951 + PNG/TIFF predictors) | **`core:compress/deflate` + capa propia streaming/paralela** | Descompresión por chunks acotados + predictores PNG (`Sub/Up/Average/Paeth`) vectorizados con `core:simd` |
| `DCTDecode` (JPEG Baseline, Progresivo, 12-bit, SOF3, Aritmético, CMYK/YCCK) | **`core:image/jpeg` + wrapper de ROI/escalado** | Escalado IDCT reducido cuando la matriz CTM proyecta < 1:1 y paralelismo por intervalos DRI |
| `CCITTFaxDecode` (ITU-T T.4 G3 1D/2D y T.6 G4) | **100 % Odin propio** | Búfer de 2 líneas (referencia + actual) en **1 bit/píxel**, inmune a runs infinitos o anchuras falsas |
| `JBIG2Decode` (ISO/IEC 14492 / T.88) | **100 % Odin propio** | MQ-coder + regiones genéricas/texto/halftone/refinamiento en 1 bit/píxel; validado contra los 111 vectores abiertos de SerenityOS |
| `JPXDecode` (JPEG 2000 Part 1, ISO/IEC 15444-1) | **Núcleo propio en Odin por *tiles*** (+ flag de respaldo temporal opcional a OpenJPEG si hiciera falta en transición) | Decodificación por *tile* y nivel de resolución (descarte de subbandas wavelet no visibles al zoom pedido) |
| **Cifrado** (RC4 40–128, AES-128, AES-256 R=5/R=6) | **RC4 propio (~30 líneas) + `core:crypto/aes|sha2|legacy/md5`** | Descifrado al vuelo por stream sin duplicar archivos en disco ni RAM |

### ADR-008 — Estándares Abiertos de Tipografía y Texto

* **Decisión:** Implementar desde cero en Odin la lectura y trazado de contornos de todas las familias tipográficas de ISO 32000-1 sin depender de FreeType ni `stb_truetype`:
  * **TrueType / OpenType (`sfnt`):** tablas `head`, `hhea`, `hmtx`, `maxp`, `loca`, `glyf` (simples y compuestos), `cmap` (formatos 0, 4, 6, 12, 13, 14), `post`, `OS/2`. Incluye una **VM de instrucciones TrueType acotada en pasos y memoria** para fuentes que posicionan o ensamblan glifos mediante bytecode (`fpgm`/`prep`/`glyf` instructions).
  * **CFF / Type 2 (`CFF ` / OpenType CFF):** parser de `INDEX`/`DICT` y máquina de charstrings Type 2 con subrutinas locales/globales acotadas contra recursión.
  * **Type 1 (PFA/PFB):** descifrado `eexec`, parser de diccionarios y charstrings Type 1 + manejo de `seac` sin ciclos.
  * **Type 3:** compilación recursiva del diccionario `/CharProcs` mediante el mismo intérprete de páginas con guarda de profundidad.
  * **Type 0 / CIDFont y CMap:** parser de CMap **estrictamente iterativo** (inmune a `cmap_enorme`), `ToUnicode`, `Identity-H/V`, tablas `Adobe Glyph List`, `ZapfDingbats` y CMaps CJK públicos (BSD-3-Clause).
  * **Sustitución de fuentes no incrustadas:** resolución determinista con fuentes libres/abiertas estándar (p. ej. **TeX Gyre / Liberation / URW Base 35 + Noto** para Unicode/CJK, resueltas del sistema o empaquetadas con licencia libre documentada en `NOTICE`).

### ADR-009 — Colorimetría, Sombreados 1–7 y Transparencia Completa (§11)

* **Espacios de color:** `DeviceGray`, `DeviceRGB`, `DeviceCMYK` (perfil ICC si existe, o conversión perceptual calibrada CIELAB / FOGRA39L + compensación de punto negro ISO 18619 cuando falta perfil), `CalGray`, `CalRGB`, `Lab`, `Indexed`, `Pattern`, `Separation`, `DeviceN` e `ICCBased` (parser propio de perfiles ICC v2/v4 matriz-TRC y LUT/CLUT).
* **Sombreados (Shading Types 1–7):** evaluación por función (1), axial (2), radial (3), mallas de Gouraud libres (4) y en retícula (5), parches de Coons (6) y Tensor-Product (7) mediante subdivisión adaptativa en `f64` ajustada al tamaño de píxel de la banda activa.
* **Transparencia (§11):** soporte completo de grupos aislados (`/I true`), no aislados (`/I false`), *knockout* (`/K true`), máscaras suaves `/SMask` (`/Alpha` y `/Luminosity` con `/BC` y `/TR`), y los **16 modos de mezcla** estándar de PDF en espacio lineal/sRGB según especificación.

### ADR-010 — Protocolo de Competición en PDF Arena

Para integrarse de forma limpia en `devruso-php-caca/pdf-arena`, el binario `haydee-arena` implementará exactamente el contrato definido en `medir/adaptadores/comun.h`:

* **Interfaz CLI:**
  ```text
  haydee-arena FICHERO.pdf LADO_PX PREFIJO PAGINA [PAGINA...]
  ```
* **Salida estándar (líneas JSON con `fflush` inmediato, tiempos de reloj monotónico con `time.tick_now()`):**
  ```json
  {"paso":"motor","nombre":"Haydee","version":"0.1.1"}
  {"paso":"abrir","s":0.002100,"paginas":1000000}
  {"paso":"pagina","n":1,"s":0.014500,"pt":[612.000,792.000],"px":[773,1000]}
  ```
* **Reglas de juego limpio garantizadas:**
  * Escribir el archivo `PREFIJO_pN.ppm` queda fuera de la medición de `s`, tal como dicta `comun.h`.
  * Cero reconocimiento de nombres de archivo, hashes, comentarios o estructura de `generar.py`. Toda ruta rápida comprueba invariantes puramente matemáticos/ISO 32000-1 y cae siempre al intérprete general si las precondiciones no se cumplen al 100 %.

---

## 5. Diseño Detallado del Diferencial Humanitario ("Mejora el Mundo")

Mientras `haydee-arena` compite con sobrecarga cero, el binario/librería principal `haydee` convierte cada documento PDF complejo o inaccesible en conocimiento utilizable por cualquier persona:

1. **Reconstrucción Semántica en Un Solo Pase (`semantic/`):**
   * **Con `StructTreeRoot`:** recorre el árbol de estructura lógica oficial (ISO 32000-1 §14.7), respeta atributos `/Alt`, `/ActualText`, `/Lang` y vincula cada `MCID` con las cajas reales de texto y figuras.
   * **Sin `StructTreeRoot` (caso mayoritario en documentos reales):** captura un *span* ligero por cada `Tj`/`TJ` con `(x0, y0, x1, y1, font_size, bold/italic_flags, unicode_text)` y reglas vectoriales horizontales/verticales (`m/l/re` alineados):
     * **Segmentación XY-Cut recursiva** para detectar orden de lectura multi-columna sin mezclar columnas.
     * **Detección de tablas reales** cruzando líneas de rejilla y alineación tabular de columnas de texto.
     * **Clasificación estructural** (títulos/subtítulos por histograma de tamaños de fuente, listas con viñetas, superíndices/subíndices y fórmulas inline por desplazamiento de línea base, supresión opcional de cabeceras/pies repetitivos entre páginas).
     * **Exportadores abiertos:** `haydee extract --format html-aria|markdown|json-ld` listo para lectores de pantalla NVDA/VoiceOver/Orca o traductores a Braille.
2. **Lente Perceptual Adaptativo (`perceptual/`):**
   * **Modo Daltonismo (LMS):** matrices de simulación y re-mapeo perceptual para distinguir series cromáticas en gráficos y planos que dependen solo del color.
   * **Modo Baja Visión / WCAG AAA:** eleva el contraste de texto y vectores finos sobre el fondo manteniendo intactas las fotografías rasterizadas (diferenciación semántica entre tinta vectorial/texto e `Image XObject`).
   * **Modo E-Ink / Bajo Consumo:** dithering ordenado determinista y optimización monocroma de alto contraste para lectores de tinta electrónica con poca RAM.
3. **Auditoría de Accesibilidad y Resiliencia (`haydee audit`):**
   * Emite un informe legible + JSON indicando problemas concretos del PDF: fuentes sin `ToUnicode`, texto dibujado como contornos sin semántica, imágenes sin `/Alt`, ausencia de idioma `/Lang`, objetos cíclicos o streams malformados reparados al abrir.

---

## 6. Estructura Propuesta del Repositorio

```text
haydee/
├── docs/
│   └── haydee.md                  # Este documento de diseño y ADRs
├── NOTICE                         # Licencias de tablas públicas (AGL, CMaps, fuentes libres)
├── ols.json / build scripts       # Configuración de compilación Odin (release, asan, test)
├── src/
│   ├── main_cli.odin              # Binario usuario: visor CLI, extract, audit, render perceptual
│   ├── main_arena.odin            # Binario adaptador estricto para pdf-arena.com
│   ├── common/                    # Arenas, presupuesto de memoria, checked math, errores, LRU
│   ├── pdf/                       # Lexer, parser perezoso, XRef, ObjStm, PageTree, cifrado
│   ├── codec/                     # Flate/PNG SIMD, JPEG wrapper, CCITT, LZW, RLE, JBIG2, JPX
│   ├── ps4/                       # Frontend PostScript Tipo 4, SSA IR, VM SIMD, JIT opcional
│   ├── font/                      # SFNT/TrueType + VM, CFF, Type1, Type3, CMap, AGL, fallback
│   ├── gfx/                       # Estado gráfico f64, color/ICC, sombreados 1-7, transparencia
│   ├── ir/                        # Ledger espacial por bandas, culling, streaming chunking
│   ├── raster/                    # Rasterizador analítico, Span-Clip lazy, guiones, patrones
│   ├── semantic/                  # StructTreeRoot, XY-Cut, tablas, HTML5+ARIA / Markdown / Audit
│   └── perceptual/                # Transformaciones OKLab, daltonismo LMS, WCAG AAA, E-Ink
└── tests/
    ├── unit/                      # Pruebas Odin (`odin test`) por módulo y fuzzing dirigido
    ├── conformance/               # Vectores mínimos ISO 32000-1 y JBIG2 SerenityOS
    └── hostile/                   # Regresión contra bombas, ciclos y desbordamientos
```

---

## 7. Estrategia de Verificación y Hoja de Ruta

### Flujo de Verificación Continua

1. **Pruebas unitarias e invariantes en Odin (`odin test`):** cobertura de parser, aritmética verificada, XRef, CMap iterativo, cada códec, VM PostScript y rasterizador.
2. **Hardening continuo:** compilar y ejecutar el corpus de regresión bajo `-sanitize:address`, `-sanitize:memory` e `-integer-division-by-zero:trap` antes de fusionar cada hito.
3. **Validación local contra el harness oficial de `pdf-arena`:**
   * **Hito Conformidad:** `conforme.py` (todas las features + 7 rejillas JBIG2).
   * **Hito Estabilidad:** `hostil.py` + fuzzing sin `cierre`, `cuelgue` ni fuga de memoria.
   * **Hito Realidad:** `corrientes.py` (400 páginas sintéticas) + `reales.py` (corpus `pdf.js` frente a consenso de jueces).
   * **Hito Monstruos e Interactividad:** `generar.py todos` con múltiples semillas aleatorias y `--escritura` alternativas (`1`, `2`, `3`, `4+`) + `interactividad.py` + `internet.py`.
4. **Validación Semántica y Perceptual:** batería propia de papers académicos multi-columna, formularios públicos y gráficos científicos verificando orden de lectura, extracción tabular y contraste WCAG AAA.

### Hitos de Construcción (M0 – M6)

* **M0 — Cimientos y Harness:** estructura de paquetes en Odin, sistema de 4 arenas con presupuesto duro, `Budget_Reader`, adaptador `haydee-arena` validado con salida JSON+PPM válida.
* **M1 — Núcleo PDF + Flate/JPEG/Cifrado:** parser perezoso, XRef clásica + `XRefStm` + `ObjStm`, árboles `/Pages` de hasta 1M páginas en $O(1)$ al abrir, RC4/AES, texto básico con fuentes estándar abiertas.
* **M2 — Rasterizador Analítico por Bandas + Gráficos Core:** estado gráfico `f64`, trazos, rellenos Non-Zero/Even-Odd, `Span-Clip` *lazy*, `Form XObjects`, sombreados axiales/radiales y transparencia completa (16 modos + `SMask`).
* **M3 — Tipografía y Códecs Completos:** TrueType (+ VM acotada), CFF, Type 1, Type 3, CMap iterativo; `CCITT G3/G4`, `LZW`, `JBIG2` (111 casos SerenityOS) y `JPX`.
* **M4 — Compilador Tipo 4 + Resiliencia Extrema:** SSA + VM `core:simd`, sombreados 4–7 (mallas Gouraud/Coons/Tensor), culling/convergencia de patrones anidados, guiones subpíxel, trazos de longitud cero y fuzzing masivo con sanitizers.
* **M5 — Motor Semántico Universal y Lente Perceptual:** `StructTreeRoot`, XY-Cut, tablas vectoriales, exportadores HTML5+ARIA/Markdown, transformaciones OKLab/daltonismo/E-Ink y `haydee audit`.
* **M6 — Optimización de Interactividad y PR a PDF Arena:** perfilado en Apple Silicon (`-o:speed -microarch:native`), ajuste de cachés LRU entre páginas, pruebas cruzadas con semillas ocultas y apertura de PR oficial en `pdf-arena`.

---

## 8. Puntos de Decisión Abiertos para Iterar

* **Tier 2 JIT nativo en `ps4/`:** comenzaremos con **VM SSA vectorizada sobre `core:simd`** (portátil, 100 % Odin seguro, sin riesgo de seguridad W^X) y mediremos si `oraculo` / `firmamento` / `enigma` requieren activar el emisor nativo AArch64 verificado por equivalencia o cómputo Metal en macOS para cumplir sobrados los tiempos de PDF Arena.
* **Empaquetado de fuentes de sustitución libres:** decidir durante M3 si `haydee-arena` embebe un subconjunto mínimo comprimido de familias libres (p. ej. TeX Gyre / Liberation + Noto Symbols) en el binario o las resuelve desde una ruta fija junto al ejecutable para mantener el binario compacto.
* **Interfaz interactiva de usuario (`haydee`):** el motor central (`libhaydee`) será agnóstico de GUI; inicialmente expondremos CLI + servidor/adaptador PPM, dejando abierta la futura interfaz gráfica nativa ligera en Odin (`vendor:sdl3` / `Metal` / `wgpu`) reutilizando las mismas bandas y el Lente Perceptual.
