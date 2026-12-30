# PerchBrowser

Navegador ligero para la barra de menús de macOS (Swift + AppKit + WKWebView), sin dependencias externas.
Especificación completa: `menubar-browser-spec.md`.

## How to build & run

**Con Xcode (recomendado)**

1. Abre `PerchBrowser.xcodeproj`.
2. Target `PerchBrowser`, destino *My Mac*. En *Signing & Capabilities* elige tu Team, o deja “Sign to Run Locally”.
3. `⌘R`. Aparece solo el icono 🌐 en la barra de menús (sin Dock, sin ventana).

**Desde la línea de comandos (requiere Xcode instalado para los macros de SwiftUI)**

```bash
Scripts/build-app.sh release     # genera build/PerchBrowser.app (firma ad-hoc)
open build/PerchBrowser.app
```

**Instalar como app normal (recomendado)**

```bash
Scripts/install-app.sh           # compila, cierra la copia abierta, copia a /Applications y la abre
```

Después puedes abrirla desde Launchpad o Spotlight. Para que arranque al iniciar sesión, usa
`•••` → **Open at Login** (ver abajo). Esa opción solo funciona desde `/Applications`.

**Icono de la app (personalizable)**

`PerchBrowser/AppIcon.icon` es un icono en capas de **Icon Composer** (el formato de macOS Tahoe). Ábrelo con doble
clic (o desde Xcode) y cambia el color/degradado de fondo, la capa del globo, y los estilos *Default / Dark /
Clear / Tinted*. Esos estilos son los que cambia macOS en *Ajustes del Sistema → Apariencia → Icono y
widget*, igual que los iconos nativos. Después ejecuta `Scripts/install-app.sh` para recompilarlo.

- `Scripts/build-app.sh` compila el `.icon` con `actool` (viene con Xcode). Si no está disponible, usa
  `PerchBrowser/AppIcon.icns`, un icono plano de respaldo.
- Para regenerar el diseño base: `swiftc -o /tmp/make-icon Scripts/make-icon.swift && /tmp/make-icon [R G B]`
  (componentes 0–1 del color de fondo). Sobrescribe `AppIcon.icon` y `AppIcon.icns`.
- Si Finder/Launchpad siguen mostrando el icono viejo: `killall Dock Finder`.

**Abrir al iniciar sesión**

Entra al menú `•••` del popover y activa **Open at Login**. Usa `SMAppService`, así que el estado coincide
siempre con *Ajustes del Sistema → General → Elementos de inicio de sesión*. Si macOS pide aprobación, la
alerta te lleva directo a esos ajustes. Para quitarla, desactiva la misma opción.

Uso:

| Acción | Resultado |
| --- | --- |
| Clic en el icono | Abre/cierra el popover. Si hay ventana flotante, la re-acopla al popover |
| Clic derecho en el icono | Menú con *Open / Re-dock* y *Quit* |
| `⌘⌥B` (global) | Muestra/oculta el navegador y enfoca la barra de direcciones |
| Cursor en el borde superior (~0.45 s) | Aparece la barra de navegación + pestañas |
| `⌘L` / `⌘T` / `⌘W` | Dirección / nueva pestaña / cerrar pestaña |
| `⌘⇧N` | Nueva pestaña privada |
| `⌘⇧]` `⌘⇧[` o `⌃Tab` | Siguiente / anterior pestaña |
| `⌘[` `⌘]` `⌘R` | Atrás / adelante / recargar |
| `⌘⇧D` | Tear-off / re-dock |
| Botón de pin | Tear-off + siempre encima (o alterna siempre-encima si ya es flotante) |
| Botón de perfil | Perfil de la pestaña: Default, perfiles con nombre o Private (ver *Perfiles*) |
| Botón `•••` | Ajustes de la ventana flotante, buscador, memoria, salir |

Valores por defecto (en `Settings.swift`): siempre encima **off**, recordar tamaño/posición **on**, snap **off**,
opacidad 100 % (mínimo 40 %), sesión **persistente**, buscador Google. El hotkey, el tope de pestañas
(8) y el tiempo de idle-suspend (10 min) son constantes en `Config`.

**Pestaña que sigue ejecutándose en background:** clic derecho sobre la pestaña → *Keep Running in Background*
(o `⌘⇧K`). Aparece un icono de flechas circulares en la pestaña. Esa pestaña conserva su WKWebView aunque no
esté en pantalla: sigue cargando, descargando y ejecutando su JS, y al volver a ella está exactamente igual.
Hay un tope configurable en `•••` → **Background Tabs Limit** (1–8, por defecto 3; valor en
`Config.defaultMaxKeptAliveTabs`). **Cada pestaña en background es un proceso WebContent más, así que subir el
número aumenta el uso de RAM**; el submenú lo recuerda. Bajar el límite no detiene las pestañas ya marcadas, solo
impide marcar más (desmárcalas con clic derecho). Al reiniciar
la app, las marcadas se vuelven a cargar al arrancar. Limitaciones: fuera de pantalla WebKit limita los timers
y la animación, así que tareas pesadas en JS pueden ir más lento, y los diálogos JS de esa pestaña se responden
solos (alert → OK, confirm → Cancelar) para que no aparezcan encima de la pestaña visible.

**Verificar “un solo WKWebView vivo”:** abre Activity Monitor, busca `WebContent`. Con varias pestañas abiertas
debe haber un único `com.apple.WebKit.WebContent` de PerchBrowser (más uno por cada pestaña marcada para background). El menú `•••` muestra además
`Live web views: 1 · Tabs: N` y la memoria (`phys_footprint`) del proceso de la app.

## Estructura

```
PerchBrowser/
  main.swift                       entrada (.accessory = LSUIElement)
  AppDelegate.swift                ciclo de vida, menú principal mínimo (⌘Q, Edit, atajos)
  StatusItemController.swift       icono de la barra de menús
  BrowserModeCoordinator.swift     popover <-> ventana flotante, idle-suspend
  BrowserContentViewController.swift  tabs + chrome + contenedor del web view (único, se mueve entre hosts)
  TabModel.swift / TabManager.swift   modelo y suspensión/restauración; aquí se impone “1 WKWebView vivo”
  TabStripView.swift               tira de pestañas (desplazable, hasta 16)
  FindBarView.swift                barra de búsqueda en la página (⌘F, ⌘G, ⇧⌘G)
  SettingsWindow.swift             ventana de ajustes en SwiftUI (⌘,), se crea al abrirla
  Blocklists.swift                 bloqueo de anuncios, rastreadores y avisos de cookies (WKContentRuleList)
  HistoryStore.swift               historial local en SQLite + FTS5 (búsqueda), sin Private Mode
  HistoryWindow.swift              ventana Historial (buscar y abrir en pestaña nueva)
  Favorites.swift                  favoritos (lista en UserDefaults, menú •••)
  AddressSuggestions.swift         lista de sugerencias bajo la barra de direcciones
  MediaControls.swift              medios al ocultar (detección de reproducción) e imagen en imagen
  PageScreenshot.swift             capturas (área visible o página entera) como imagen o PNG
  SiteStyles.swift                 CSS y JavaScript por sitio (almacenamiento y scripts de usuario)
  SiteStyleEditor.swift            editor de CSS y JavaScript por sitio
  ReaderMode.swift                 modo lectura: extrae el artículo y muestra la superposición
  Readability.js                   Readability de Mozilla (Apache-2.0), usada por el modo lectura
  QuickSwitcher.swift              ⌘K: buscar entre pestañas abiertas, favoritos e historial reciente
  FuzzyMatch.swift                 coincidencia aproximada (letras en orden) para ⌘K
  ABPConverter.swift               convierte listas estilo Adblock Plus a reglas de WebKit (sin red)
  BlocklistUpdater.swift           descarga opcional de las listas (desactivada por defecto)
  Blocklists/                      listas EasyList incluidas + NOTICE.txt (licencias)
  Profiles.swift                   perfiles: un `WKWebsiteDataStore` por perfil, y el privado que se borra al cerrar
  WebViewFactory.swift             configuración mínima; el data store lo elige el perfil de la pestaña
  WebNavigationHandler.swift       navegación 100 % dentro de la app, errores, descargas + notificaciones, popups de login
  AddressBarController.swift       URL vs búsqueda
  FloatingWindow.swift             NSWindow plano + redimensionado por los 4 bordes y esquinas
  GlobalHotKey.swift               Carbon RegisterEventHotKey (único archivo con Carbon)
  Settings.swift                   UserDefaults tipado + constantes (`Config`)
  MemoryReporter.swift             memoria del proceso (phys_footprint, TASK_VM_INFO)
```

## Memory notes

- **WKWebView (sistema)** en vez de Chromium/CEF: reutiliza los servicios XPC de WebKit del sistema, no se
  empaqueta ningún binario y el coste incremental de RAM es el menor posible. La app pesa unos cientos de KB.
- **Un WKWebView en primer plano** (`TabManager.liveWebView`): se crea en `materialize(_:)` (con
  `precondition(foreground == nil)`). Las excepciones son las pestañas marcadas *keep running in background*, que
  viven en `TabManager.background` (tope `Settings.maxKeptAliveTabs`). Cualquier cambio de pestaña pasa por
  `suspendForeground` (aparcar o liberar) → materializar.
- **Pestañas inactivas = datos, no vistas:** URL + título + `interactionState` (historial, scroll, formularios).
  Se hace `removeFromSuperview()`, se anulan delegados/KVO y se suelta la única referencia fuerte, de modo que
  el WKWebView y su proceso WebContent se liberan. Reactivar re-ejecuta el JS de la página desde el estado
  restaurado (coste de CPU a cambio de RAM).
- **Pestaña en primer plano viva** aunque se oculte la ventana: cuesta un proceso web de RAM, pero el reabrir es
  instantáneo y conserva scroll, formularios y sesión. Es el equilibrio buscado.
- **Idle-suspend opcional:** si la UI permanece oculta `Config.idleSuspendInterval` (10 min) también se suspende la
  pestaña activa; al reabrir se muestra “Tap to reload”. Es un `Timer` de un solo disparo con tolerancia de 30 s
  (se cancela al mostrar), sin polling.
- **Presión de memoria:** un `DispatchSource` de memory pressure suspende la pestaña activa si la UI está oculta
  (aviso) y, en estado crítico, detiene también las pestañas en background (conservan la marca y su estado).
  La página visible nunca se toca mientras el usuario la mira.
- **Procesos que terminan:** si macOS cierra el proceso WebContent (crash o falta de memoria) no se recarga solo:
  la pestaña visible muestra “Reload” y una pestaña en background pasa a suspendida. Así se evitan bucles.
- **Escrituras agrupadas:** los cambios de título/URL se guardan en UserDefaults como mucho una vez por segundo
  (y al salir); el marco de la ventana flotante se guarda al terminar de moverla o redimensionarla.
- **Arranque perezoso:** al iniciar solo se restauran metadatos de pestañas; ni ventana, ni vistas de la UI, ni
  WKWebView hasta el primer clic.
- **Perfiles:** cada pestaña usa un `WKWebsiteDataStore`: `.default()` para Default, `forIdentifier:` para cada perfil
  con nombre, y un único `.nonPersistent()` para las pestañas privadas, que se libera al cerrar la última. No se usa `WKProcessPool`: desde macOS 12 está deprecado y no tiene efecto.
- **Configuración mínima:** sin gestos/funciones innecesarias, AirPlay desactivado. (`URLCache.shared` no se
  configura: WKWebView usa la caché del proceso de red de WebKit, no la de la app.)
- **UI sin coste en reposo:** la barra se crea con la primera apertura, se muestra con un `DispatchWorkItem` de
  0.45 s (cancelable) y un fundido de 0.12 s (sin animación con *Reduce Motion*); no hay timers periódicos. Solo
  hay 5 KVO en el web view vivo, invalidados al suspender. El timer de snap solo existe durante un arrastre. El
  `MutationObserver` del script de pantalla completa solo observa mientras hay un elemento en pantalla completa.
- **Ventana flotante efímera:** se destruye al re-acoplar (no queda una ventana vacía en memoria); el mismo
  `BrowserContentViewController` se mueve entre hosts sin reconstruir el stack web.
- **Medición:** `•••` → *App memory* (proceso de la app; la página vive en `WebContent`). Orientativo: la app sola
  en reposo ronda decenas de MB; con una página ligera, un proceso WebContent adicional. Valores reales:
  compruébalos en Activity Monitor.

## Privacidad

- **Bloqueo de anuncios, rastreadores y avisos de cookies**: ajustes ▸ Privacidad. Las listas EasyList van incluidas en la app y se convierten a reglas de WebKit al abrir. Los cambios afectan a las páginas que se carguen a partir de ahora.
- **Actualizar listas (opcional, desactivado por defecto)**: ajustes ▸ Filter lists. Si lo activas, PerchBrowser descarga las listas activas de easylist.to y secure.fanboy.co.nz como mucho una vez por semana (al abrir) y al pulsar «Update now». Esos servidores ven tu IP; no se envían cookies ni datos de navegación. Una descarga solo sustituye a la incluida si es una lista de filtros válida. Al desactivarlo se vuelve a las listas incluidas y se borran las descargas.
- **Rechazo automático de cookies**: ajustes ▸ Privacidad. Pulsa «Rechazar todo» en avisos de cookies de OneTrust, Cookiebot, Didomi, Usercentrics (dentro de su shadow DOM abierto) y otros que muestren ese botón, incluidos los de Quantcast («Disagree») y TrustArc («Continue without accepting»). Se aplica a las páginas que se carguen a partir de ahora.
- **Bloqueo por sitio**: en el menú ••• ▸ «Turn Off Blocking for <sitio>» (o «Turn On…» para reactivarlo). Se recuerda y vale también para sus subdominios; la página se recarga.
- **Solo HTTPS**: `http://` se sube a `https://`. Si HTTPS falla, se muestra una advertencia con **Continuar con HTTP** (válido hasta cerrar la app). `localhost` y las IP no se suben.

- **Historial**: ••• ▸ Historial… para buscar y abrir visitas en una pestaña nueva. Se guarda solo en este Mac, nunca en una pestaña privada, y se borra según ajustes ▸ Privacidad (30 días, 90 días, siempre o no guardar). Borrarlo: ••• ▸ Borrar historial…. Hay una sola base para todos los perfiles.

- **Favoritos**: ••• ▸ Añadir a favoritos guarda la página actual; ••• ▸ Favoritos lista los guardados para abrirlos en una pestaña nueva o quitarlos. No se pueden añadir desde una pestaña privada (los existentes sí se abren). Se guardan en este Mac, hasta 200.

- **Medios al ocultar**: por defecto, el audio y el vídeo siguen reproduciéndose al ocultar la ventana. Mientras un sitio reproduce medios, no se suspende su pestaña por inactividad. ••• ▸ *Pausar medios al ocultar en <sitio>* los pausa al ocultar; la opción vuelve a dejarlos reproducirse. El modo ahorro de batería los pausa siempre. ••• ▸ *Imagen en imagen* (⌘⇧P) abre el vídeo que se reproduce en una ventana flotante.

- **CSS y JavaScript por sitio**: ••• ▸ *Custom CSS & JavaScript para <sitio>…* abre un editor con dos campos. El CSS se añade al empezar a cargar la página y el JavaScript se ejecuta cuando la página ya está cargada, solo en el documento principal. Se aplica solo al host exacto (no a sus subdominios). Guardar recarga la página. El JavaScript tiene el mismo acceso que la propia página, así que solo añade código de confianza. Los datos se guardan en este Mac, también en Private Mode.

- **Perfiles**: el botón de perfil de la barra (o ••• ▸ *New Tab in Profile*) elige el perfil de la pestaña. Cada perfil tiene sus propias cookies, inicios de sesión y datos del sitio. *Default* es el almacén original, así que lo que ya tenías sigue ahí. Hay hasta 5 perfiles con nombre; se renombran o borran en ajustes ▸ *Profiles*. Borrar un perfil cierra sus pestañas y elimina sus datos. Cambiar el perfil de una pestaña recarga su dirección, sin el historial de atrás/adelante. *Private* (⌘⇧N, o el menú de perfil) es una pestaña que no guarda nada: no entra en el historial, no se guarda entre reinicios y sus datos se borran al cerrar la última pestaña privada. Las excepciones por sitio de una pestaña privada solo duran esa sesión. Si tenías activado el antiguo Private Mode, la primera vez que se abre la app se abre una pestaña privada. Cada perfil con pestañas abiertas añade un proceso de red de WebKit, unos 10–30 MB (estimación); ajustes muestra el uso de cada uno.

- **Modo lectura**: ••• ▸ *Reader Mode* o ⌘⇧R muestra solo el artículo de la página, con fuente serif o sans-serif y tamaño de 14 a 28 pt (A− / A+). La extracción usa Readability de Mozilla, que va incluida. El texto se limpia antes de mostrarlo (sin scripts, manejadores de eventos ni enlaces `javascript:`), y la vista no ejecuta JavaScript. Los enlaces se abren en una pestaña nueva. Esc o *Done* cierra el modo lectura. Las páginas sin artículo muestran un aviso.

- **Capturas**: ••• ▸ *Screenshot* copia o guarda como PNG lo visible en la página, o la página entera. La captura de página entera usa el mismo método que *Guardar como PDF*; las páginas muy largas se reducen para que el lado mayor no pase de 16 384 píxeles.

- **Barra de direcciones**: al escribir aparecen sugerencias de pestañas abiertas, favoritos e historial (la misma búsqueda que ⌘K). ↑/↓ para elegir, Enter para abrir, Esc cierra la lista. No aparecen en Private Mode para el historial.

- **⌘K**: cambiar de pestaña, abrir un favorito o una página del historial reciente. Busca por letras en orden ("swg" encuentra «Swift Guide»). Enter abre, Esc cierra.

## Navegación dentro de la app

- `decidePolicyFor … preferences:` cancela los clics en enlaces (`.linkActivated`) y los destinos sin frame
  (`target="_blank"`) y los reemite como `webView.load(URLRequest)` programático: así macOS no los trata como
  Universal Links (YouTube, etc. se quedan en la app).
- `createWebViewWith`: los popups con tamaño (`window.open(url, name, "width=…,height=…")`, p. ej. login con
  Google o pagos) se abren en una ventanita propia que conserva `window.opener`; el título muestra siempre el
  dominio. Cualquier otro `window.open` carga en el web view actual.
- Un `WKUserScript` (document start, solo el frame principal) fuerza `target=_self` en enlaces y formularios.
  No se aplica a iframes: un enlace dentro de un embed (p. ej. “Ver en YouTube”) abre en la página, no en el embed.
- Solo el frame principal puede iniciar descargas; los iframes (anuncios) no.
- Descargas en `~/Downloads`: al terminar se muestra una notificación (clic → mostrar en Finder; el permiso se
  pide en la primera descarga). Si las notificaciones están desactivadas, se abre Finder como antes. El menú
  `•••` lista las descargas en curso (con porcentaje) y las recientes de la sesión.
- `•••` → *About PerchBrowser…* muestra la versión (leída de `project.pbxproj` al compilar) y un enlace a GitHub.
- Solo `mailto:`, `tel:`, `facetime:`, `sms:` se entregan al sistema; el resto de esquemas personalizados se descartan.
- `customUserAgent` de Safari de escritorio; se ignoran los `WebKitErrorDomain` 101/102/204 y las cancelaciones.

## Limitaciones conocidas

- El popover no se puede redimensionar (limitación de macOS); para eso existe el modo flotante.
- Sin favicons, marcadores ni extensiones todavía. El historial es uno solo para todos los perfiles.
- No hay contador de elementos bloqueados ni lista de lo bloqueado: WebKit no ofrece esos datos, así que no se muestra.
- El rechazo automático no llega a los avisos dentro de shadow DOM cerrado ni a los iframes de otro dominio.
- Las listas vienen incluidas; la actualización es opcional y no se verifica con firma, solo con formato y tamaño; las reglas que WebKit no puede expresar
  exactamente (scripts de EasyList, `$popup`, `:has-text`…) se omiten, así que bloquean un poco menos.
- El `.xcodeproj` se escribió a mano. Si Xcode se queja de algo del proyecto, usa `File ▸ New ▸ Project` y
  arrastra la carpeta `PerchBrowser/`, o abre `Package.swift`.
