import QtQuick


/*
 * InputTab.qml - "Ingresso" tab of the configuration page (944 x 406)
 * ===================================================================
 *
 * Where the value of the gauge comes from: the 0-5 V sensor of the board, or a
 * signal inside a CAN frame sent by another device (ECU, PDM, another gauge).
 *
 * Left panel   source, CAN ID (typed, or picked from the IDs seen on the bus),
 *              the 8 data bytes of that ID live, and how to read the value:
 *              first byte (click on a byte), length, byte order, sign,
 *              factor, offset and timeout.
 * Right panel  preview of the value with the settings on screen, value shown
 *              by the gauge now, scale of the ring, big number in the center
 *              and peak memory.
 *
 * Position of the value
 *   The user picks bytes; the board wants the DBC numbering (start bit and
 *   length in bits, see gauge_input.h in the firmware). The conversion is
 *   done here:
 *     Intel     start bit = first byte x 8
 *     Motorola  start bit = first byte x 8 + 7
 *   A layout read from the board that is not made of whole bytes (written by
 *   hand, e.g. a 12-bit value) is kept as it is ("bit mode") and shown as
 *   start bit and length; a click on a byte goes back to the byte mode.
 *
 * Connection with App.qml
 *   App.qml places this item in the "tabInput" area of PageConfig and gives
 *   it the backend, the node and the last sensor frame. It calls fill() when
 *   parameters arrive from the board, check() before "Invia alla scheda" and
 *   send() to write the values; forget() before reading everything again.
 *   The signal edited() marks the page as not written.
 */
Item {
    id: tab
    width: 944
    height: 406

    // ---- given by App.qml ----
    property var backend: null // CanBackend ("can")
    property int node: -1 // node ID of the board
    property bool fresh: false // the board sends its sensor frame
    property var sensor: ({}) // last sensor frame (can.sensorInfo)
    property string unit: "" // unit of the gauge
    property int decimals: 1 // digits after the point
    property bool active: false // tab visible: the timers run only then

    signal edited

    // ---- settings on screen ----
    property bool supported: true // false = the firmware of the board has no CAN input
    property int src: 0 // 0 = 0-5 V sensor, 1 = CAN signal
    property bool ext: false // 29-bit ID
    property int startByte: 0 // first byte of the value (byte mode)
    property int lenBytes: 1 // 1 or 2 bytes (byte mode)
    property bool moto: false // Motorola (big endian)
    property bool sg: false // signed
    property bool bitMode: false // layout not made of whole bytes (see above)
    property int rawStart: 0 // start bit and length in bit mode
    property int rawLen: 8
    property int mainValue: 0 // big number: 0 = percent, 1 = value
    property int peakMode: 0 // peak: 0 none, 1 max, 2 min

    // True when the user changed something: fill() then updates only the copy
    // of the board (boardKey), not the fields.
    property bool userEdited: false

    // ---- live data ----
    property var frame: ({}) // last frame of the chosen ID (can.busFrame)
    property var ids: [] // IDs seen on the bus (can.busIds)
    property bool listOpen: false // ID list open
    property string boardKey: "" // settings of the board, to compare with the screen
    property var peaks: ({}) // {min, max} in tenths, from the board

    readonly property bool usable: supported && fresh
    readonly property bool canUsable: usable && src === 1

    /* ---------- Helpers ---------- */

    // Text -> number, with the comma or the point: "0,1" -> 0.1. NaN if not a number.
    function num(t) {
        var s = String(t).trim().replace(",", ".")
        if (!/^[-+]?(\d+\.?\d*|\.\d+)$/.test(s))
            return NaN
        return parseFloat(s)
    }
    // Number -> text with the comma, without useless zeros: 0.1 -> "0,1".
    function txt(v) {
        return String(Number(v.toPrecision(7))).replace(".", ",")
    }
    // Value in tenths -> text with the decimals of the gauge and its unit.
    function fmtX10(v) {
        return (v / 10).toFixed(decimals).replace(".", ",") + " " + unit
    }

    // CAN ID typed by the user: number, or -1 if not valid for the chosen type.
    function idValue() {
        var s = idField.text.trim().replace(/^0[xX]/, "")
        if (!/^[0-9a-fA-F]{1,8}$/.test(s))
            return -1
        var v = parseInt(s, 16)
        return v > (ext ? 0x1FFFFFFF : 0x7FF) ? -1 : v
    }

    // Start bit and length in the DBC numbering (see the top of this file).
    function startBit() {
        return bitMode ? rawStart : (moto ? startByte * 8 + 7 : startByte * 8)
    }
    function bitLen() {
        return bitMode ? rawLen : lenBytes * 8
    }
    // The layout parameter: start bit, length, flags (bit 0 Motorola, bit 1 signed).
    function layoutWord() {
        return startBit() + bitLen(
                    ) * 256 + (moto ? 65536 : 0) + (sg ? 131072 : 0)
    }

    // Raw number of the signal in the data bytes, like decode_raw() of the
    // firmware. null if the signal does not fit in the frame.
    function decodeRaw(bytes) {
        var bits = bytes.length * 8, r = 0, bit = startBit(), len = bitLen()
        for (var i = 0; i < len; ++i) {
            if (bit < 0 || bit >= bits)
                return null
            var b = (bytes[Math.floor(bit / 8)] >> (bit % 8)) & 1
            if (moto) {
                r = r * 2 + b // from the top bit down
                bit = (bit % 8 === 0) ? bit + 15 : bit - 1
            } else {
                r += b * Math.pow(2, i) // from the low bit up
                bit++
            }
        }
        if (sg && r >= Math.pow(2, len - 1))
            r -= Math.pow(2, len) // two's complement
        return r
    }

    // The settings that change how the value is read, as one text: equal texts
    // = the gauge already uses what is on screen. Factor and offset are rounded
    // to a float, like on the board.
    function key(s, id, e, lay, f, o) {
        return [s, id, e ? 1 : 0, lay, Math.fround(f), Math.fround(o)].join("|")
    }
    function screenKey() {
        return key(src, idValue(), ext, layoutWord(), num(facField.text),
                   num(offField.text))
    }

    function markEdited() {
        userEdited = true
        tab.edited()
    }

    /* ---------- Called by App.qml ---------- */

    // Parameters received from the board (can.sensorParams). A value not
    // received yet is undefined and is skipped.
    function fill(p) {
        if (p.inputSupported === false) {
            supported = false
            return
        }
        supported = true
        if (p.inSource === undefined || p.inCanId === undefined
                || p.inLayout === undefined || p.inFactor === undefined
                || p.inOffset === undefined)
            return

        // wait for the rest
        var bId = p.inCanId >= 2147483648 ? p.inCanId - 2147483648 : p.inCanId
        var bExt = p.inCanId >= 2147483648
        boardKey = key(p.inSource, bId, bExt, p.inLayout, p.inFactor,
                       p.inOffset)
        if (userEdited)
            return

        // keep what the user is doing
        src = p.inSource
        ext = bExt
        if (!idField.editing)
            idField.text = bId.toString(16).toUpperCase()

        // Layout: whole bytes -> byte mode, anything else -> bit mode.
        var start = p.inLayout & 0xFF
        var len = (p.inLayout >> 8) & 0xFF
        moto = ((p.inLayout >> 16) & 1) === 1
        sg = ((p.inLayout >> 17) & 1) === 1
        var first = moto ? (start - 7) / 8 : start / 8
        if ((len === 8 || len === 16) && first === Math.floor(first)
                && first >= 0 && first + len / 8 <= 8) {
            bitMode = false
            startByte = first
            lenBytes = len / 8
        } else {
            bitMode = true
            rawStart = start
            rawLen = len
        }

        facField.text = txt(p.inFactor)
        offField.text = txt(p.inOffset)
        if (p.inTimeout !== undefined)
            tmoField.text = String(p.inTimeout)
        if (p.ringMin !== undefined)
            rminField.text = txt(p.ringMin / 10)
        if (p.ringMax !== undefined)
            rmaxField.text = txt(p.ringMax / 10)
        if (p.mainValue !== undefined)
            mainValue = p.mainValue
        if (p.peakMode !== undefined)
            peakMode = p.peakMode
    }

    // Before reading everything again ("Leggi dalla scheda", page opened):
    // the fields will take the values of the board.
    function forget() {
        userEdited = false
        boardKey = ""
        listOpen = false
    }

    // Checks the fields: "" if all fine, otherwise the message for the user.
    // With the sensor as source the CAN fields are not checked (they are sent
    // only if valid).
    function check() {
        if (!supported)
            return ""
        if (src !== 1)
            return ""
        if (idValue() < 0)
            return ext ? qsTr("Ingresso: ID non valido (esadecimale, al massimo 1FFFFFFF)") : qsTr(
                             "Ingresso: ID non valido (esadecimale, al massimo 7FF; per ID più grandi spunta \"ID esteso\")")
        var f = num(facField.text)
        if (isNaN(f) || f === 0)
            return qsTr("Ingresso: il fattore deve essere un numero diverso da 0")
        if (isNaN(num(offField.text)))
            return qsTr("Ingresso: l'offset deve essere un numero")
        var t = parseInt(tmoField.text)
        if (isNaN(t) || t < 50 || t > 10000)
            return qsTr("Ingresso: timeout da 50 a 10000 ms")
        var a = num(rminField.text), b = num(rmaxField.text)
        if (isNaN(a) || isNaN(b))
            return qsTr("Ingresso: i valori dell'anello devono essere numeri")
        if (a === b)
            return qsTr("Ingresso: anello vuoto e anello pieno non possono essere uguali")
        if (Math.abs(a) > 200000000 || Math.abs(b) > 200000000)
            return qsTr("Ingresso: valori dell'anello troppo grandi")
        return ""
    }

    // Writes the settings on the board (used at once, not saved). The source
    // goes last: the gauge switches to CAN when everything else is already set.
    function send() {
        if (!supported || !backend)
            return
        backend.writeParam(node, 0x0D, 0, mainValue)
        backend.writeParam(node, 0x0E, 0, peakMode)

        var id = idValue()
        if (id >= 0)
            backend.writeParam(node, 0x41, 0, id + (ext ? 2147483648 : 0))
        backend.writeParam(node, 0x42, 0, layoutWord())
        var f = num(facField.text), o = num(offField.text)
        if (!isNaN(f) && f !== 0)
            backend.writeFloatParam(node, 0x43, f)
        if (!isNaN(o))
            backend.writeFloatParam(node, 0x44, o)
        var t = parseInt(tmoField.text)
        if (!isNaN(t) && t >= 50 && t <= 10000)
            backend.writeParam(node, 0x45, 0, t)
        var a = num(rminField.text), b = num(rmaxField.text)
        if (!isNaN(a))
            backend.writeParam(node, 0x46, 0, Math.round(a * 10))
        if (!isNaN(b))
            backend.writeParam(node, 0x47, 0, Math.round(b * 10))
        backend.writeParam(node, 0x40, 0, src)
        userEdited = false // the read-back fills the fields again
    }

    /* ---------- Timers ---------- */

    // Live bytes of the chosen ID, 5 times per second.
    Timer {
        interval: 200
        repeat: true
        running: tab.active && tab.backend !== null
        triggeredOnStart: true
        onTriggered: {
            var id = tab.idValue()
            tab.frame = id >= 0 ? tab.backend.busFrame(id, tab.ext) : ({
                                                                           "seen": false
                                                                       })
            if (tab.listOpen)
                tab.ids = tab.backend.busIds()
        }
    }

    // Peaks of the board, once a second (only with the new firmware).
    Timer {
        interval: 1000
        repeat: true
        running: tab.active && tab.usable && tab.backend !== null
        triggeredOnStart: true
        onTriggered: {
            var p = tab.backend.sensorParams(tab.node)
            tab.peaks = {
                "min": p.peakMin,
                "max": p.peakMax
            }
            tab.backend.readParam(tab.node, 0x48, 0)
            tab.backend.readParam(tab.node, 0x48, 1)
        }
    }

    /* ---------- Small parts used below ---------- */

    // Selectable button (blue border when on).
    component Chip: Rectangle {
        id: chip
        property string label: ""
        property bool selected: false
        property bool usable: true
        signal picked
        height: 30
        radius: 8
        color: selected ? "#0E2A52" : "#0A1830"
        border.color: selected ? "#1E7BFF" : "#2A4570"
        border.width: 1
        opacity: usable ? 1.0 : 0.4

        Text {
            anchors.fill: parent
            text: chip.label
            color: chip.selected ? "#FFFFFF" : "#8FA3BF"
            font.pixelSize: 13
            font.bold: true
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
        MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: chip.usable ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: if (chip.usable)
                           chip.picked()
        }
    }

    // Text field with an optional unit on the right.
    component Field: Rectangle {
        id: fld
        property alias text: inp.text
        property alias editing: inp.activeFocus
        property string suffix: ""
        property bool usable: true
        signal edited
        width: 120
        height: 34
        radius: 8
        color: "#0A1830"
        border.color: inp.activeFocus ? "#1E7BFF" : "#2A4570"
        border.width: 1
        opacity: usable ? 1.0 : 0.4

        TextInput {
            id: inp
            x: 10
            width: parent.width - 20 - (fld.suffix !== "" ? 34 : 0)
            height: 34
            color: "#FFFFFF"
            font.family: "Consolas"
            font.pixelSize: 14
            selectByMouse: true
            clip: true
            enabled: fld.usable
            verticalAlignment: Text.AlignVCenter
            onTextEdited: fld.edited()
        }
        Text {
            x: parent.width - 40
            width: 32
            height: 34
            text: fld.suffix
            color: "#8FA3BF"
            font.pixelSize: 12
            horizontalAlignment: Text.AlignRight
            verticalAlignment: Text.AlignVCenter
            elide: Text.ElideRight
        }
    }

    // Small gray title above a control.
    component Lbl: Text {
        height: 16
        color: "#8FA3BF"
        font.pixelSize: 12
        font.bold: true
    }

    // Panel with a title and a line under it, like the other tabs.
    component Panel: Rectangle {
        id: pnl
        property string title: ""
        radius: 10
        color: "#0C1B33"
        border.color: "#1B3050"
        border.width: 1

        Rectangle {
            x: 0
            y: 34
            width: pnl.width
            height: 1
            color: "#1B3050"
        }
        Text {
            x: 16
            y: 7
            height: 20
            text: pnl.title
            color: "#FFFFFF"
            font.pixelSize: 14
            font.bold: true
            verticalAlignment: Text.AlignVCenter
        }
    }

    /* ================= LEFT PANEL: source and CAN signal ================= */
    Panel {
        id: left
        x: 0
        y: 0
        width: 560
        height: 406
        title: qsTr("Da dove arriva il valore")

        Lbl {
            x: 16
            y: 44
            text: qsTr("Sorgente")
        }
        Chip {
            x: 16
            y: 62
            width: 160
            label: qsTr("Sensore 0-5 V")
            selected: tab.src === 0
            usable: tab.usable
            onPicked: {
                tab.src = 0
                tab.markEdited()
            }
        }
        Chip {
            x: 184
            y: 62
            width: 160
            label: qsTr("Messaggio CAN")
            selected: tab.src === 1
            usable: tab.usable
            onPicked: {
                tab.src = 1
                tab.markEdited()
            }
        }

        // Everything below is used only with the CAN source.
        Item {
            id: canPart
            x: 0
            y: 100
            width: 560
            height: 306
            opacity: tab.canUsable ? 1.0 : 0.4
            enabled: tab.canUsable

            // ---- ID ----
            Lbl {
                x: 16
                y: 6
                text: qsTr("ID del messaggio (esadecimale)")
            }
            Text {
                x: 16
                y: 24
                width: 26
                height: 34
                text: "0x"
                color: "#8FA3BF"
                font.family: "Consolas"
                font.pixelSize: 14
                verticalAlignment: Text.AlignVCenter
            }
            Field {
                id: idField
                x: 40
                y: 24
                width: 130
                onEdited: tab.markEdited()
            }
            // Button that opens the list of the IDs seen on the bus.
            Rectangle {
                x: 176
                y: 24
                width: 34
                height: 34
                radius: 8
                color: tab.listOpen ? "#0E2A52" : "#0A1830"
                border.color: tab.listOpen ? "#1E7BFF" : "#2A4570"
                border.width: 1
                Text {
                    anchors.fill: parent
                    text: "\u25BE"
                    color: "#C9D6EA"
                    font.pixelSize: 16
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                }
                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        tab.ids = tab.backend ? tab.backend.busIds() : []
                        tab.listOpen = !tab.listOpen
                    }
                }
            }
            Chip {
                x: 220
                y: 26
                width: 150
                label: qsTr("ID esteso (29 bit)")
                selected: tab.ext
                onPicked: {
                    tab.ext = !tab.ext
                    tab.markEdited()
                }
            }
            // Rate of the chosen ID, or why there are no bytes.
            Text {
                x: 380
                y: 24
                width: 164
                height: 34
                text: tab.idValue(
                          ) < 0 ? qsTr("ID non valido") : !tab.frame.seen ? qsTr("nessun messaggio con questo ID") : tab.frame.ageMs > 2000 ? qsTr("non arriva da %1 s").arg(Math.round(tab.frame.ageMs / 1000)) : qsTr("\u25CF %1 msg/s").arg(tab.frame.hz)
                color: (tab.frame.seen
                        && tab.frame.ageMs <= 2000) ? "#22C55E" : "#F87171"
                font.pixelSize: 12
                font.bold: true
                wrapMode: Text.WordWrap
                horizontalAlignment: Text.AlignRight
                verticalAlignment: Text.AlignVCenter
            }

            // ---- the 8 data bytes, live ----
            Lbl {
                x: 16
                y: 70
                text: qsTr("Byte ricevuti dal vivo · clicca il primo byte del valore")
            }
            Repeater {
                model: 8
                delegate: Item {
                    id: cell
                    readonly property bool live: tab.frame.seen === true
                                                 && tab.frame.ageMs <= 2000
                    readonly property bool has: live && index < tab.frame.dlc
                    readonly property bool sel: !tab.bitMode
                                                && index >= tab.startByte
                                                && index < tab.startByte + tab.lenBytes
                    x: 16 + index * 66
                    y: 88
                    width: 60
                    height: 58

                    Text {
                        width: 60
                        height: 14
                        text: qsTr("byte %1").arg(index)
                        color: "#8FA3BF"
                        font.pixelSize: 11
                        horizontalAlignment: Text.AlignHCenter
                    }
                    Rectangle {
                        y: 16
                        width: 60
                        height: 40
                        radius: 7
                        color: cell.sel ? "#16305A" : "#12274A"
                        border.color: cell.sel ? "#1E7BFF" : "#2A4570"
                        border.width: cell.sel ? 2 : 1
                        Text {
                            anchors.fill: parent
                            text: cell.has ? ((tab.frame.bytes[index] < 16 ? "0" : "")
                                              + tab.frame.bytes[index].toString(
                                                  16).toUpperCase()) : "--"
                            color: cell.sel ? "#CFE3FF" : "#FFFFFF"
                            font.family: "Consolas"
                            font.pixelSize: 16
                            font.bold: true
                            horizontalAlignment: Text.AlignHCenter
                            verticalAlignment: Text.AlignVCenter
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                tab.bitMode = false
                                tab.startByte = Math.min(index,
                                                         8 - tab.lenBytes)
                                tab.markEdited()
                            }
                        }
                    }
                }
            }

            // ---- how to read the value ----
            Lbl {
                x: 16
                y: 156
                text: qsTr("Lunghezza")
            }
            Chip {
                x: 16
                y: 174
                width: 70
                label: qsTr("1 byte")
                selected: !tab.bitMode && tab.lenBytes === 1
                onPicked: {
                    tab.bitMode = false
                    tab.lenBytes = 1
                    tab.markEdited()
                }
            }
            Chip {
                x: 92
                y: 174
                width: 70
                label: qsTr("2 byte")
                selected: !tab.bitMode && tab.lenBytes === 2
                onPicked: {
                    tab.bitMode = false
                    tab.lenBytes = 2
                    tab.startByte = Math.min(tab.startByte, 6)
                    tab.markEdited()
                }
            }
            Lbl {
                x: 184
                y: 156
                text: qsTr("Ordine dei byte")
            }
            Chip {
                x: 184
                y: 174
                width: 100
                label: qsTr("Motorola")
                selected: tab.moto
                onPicked: {
                    tab.moto = true
                    tab.markEdited()
                }
            }
            Chip {
                x: 290
                y: 174
                width: 80
                label: qsTr("Intel")
                selected: !tab.moto
                onPicked: {
                    tab.moto = false
                    tab.markEdited()
                }
            }
            Lbl {
                x: 392
                y: 156
                text: qsTr("Segno")
            }
            Chip {
                x: 392
                y: 174
                width: 152
                label: qsTr("Con segno (±)")
                selected: tab.sg
                onPicked: {
                    tab.sg = !tab.sg
                    tab.markEdited()
                }
            }

            Lbl {
                x: 16
                y: 216
                text: qsTr("Fattore")
            }
            Field {
                id: facField
                x: 16
                y: 234
                text: "1"
                onEdited: tab.markEdited()
            }
            Lbl {
                x: 148
                y: 216
                text: qsTr("Offset")
            }
            Field {
                id: offField
                x: 148
                y: 234
                text: "0"
                onEdited: tab.markEdited()
            }
            Lbl {
                x: 280
                y: 216
                text: qsTr("Timeout")
            }
            Field {
                id: tmoField
                x: 280
                y: 234
                text: "500"
                suffix: "ms"
                onEdited: tab.markEdited()
            }
            Text {
                x: 412
                y: 230
                width: 136
                height: 42
                text: qsTr("valore = grezzo × fattore + offset")
                color: "#8FA3BF"
                font.pixelSize: 11
                wrapMode: Text.WordWrap
                verticalAlignment: Text.AlignVCenter
            }

            // Note at the bottom: bit mode, or a hint.
            Text {
                x: 16
                y: 278
                width: 528
                height: 20
                text: tab.bitMode ? qsTr("Posizione impostata a bit: bit %1, %2 bit. Clicca un byte per tornare ai byte.").arg(
                                        tab.rawStart).arg(tab.rawLen) : qsTr(
                                        "Se il messaggio non arriva per il tempo di timeout il gauge mostra NO SIGNAL.")
                color: tab.bitMode ? "#F5A524" : "#8FA3BF"
                font.pixelSize: 11
                elide: Text.ElideRight
                verticalAlignment: Text.AlignVCenter
            }
        }
    }

    /* ================= RIGHT PANEL: check, ring, display ================= */
    Panel {
        x: 576
        y: 0
        width: 368
        height: 406
        title: qsTr("Controllo e display")

        // ---- preview with the settings on screen ----
        Lbl {
            x: 16
            y: 44
            text: qsTr("Anteprima con queste impostazioni")
        }
        Text {
            id: prevText
            readonly property var raw: (tab.src === 1 && tab.frame.seen === true
                                        && tab.frame.ageMs <= 2000) ? tab.decodeRaw(
                                                                          tab.frame.bytes) : null
            readonly property real value: raw === null ? NaN : raw * tab.num(
                                                             facField.text) + tab.num(
                                                             offField.text)
            x: 16
            y: 60
            width: 336
            height: 30
            text: tab.src !== 1 ? qsTr(
                                      "valore dal sensore 0-5 V") : (raw === null
                                                                     || isNaN(
                                                                         value)) ? "- - -" : value.toFixed(tab.decimals).replace(".", ",") + " " + tab.unit
            color: tab.src === 1 ? "#FFFFFF" : "#8FA3BF"
            font.pixelSize: tab.src === 1 ? 22 : 14
            font.bold: true
            verticalAlignment: Text.AlignVCenter
        }
        Text {
            x: 16
            y: 90
            width: 336
            height: 16
            text: prevText.raw === null ? "" : qsTr("grezzo %1").arg(
                                              prevText.raw)
            color: "#8FA3BF"
            font.family: "Consolas"
            font.pixelSize: 12
        }

        // ---- value shown by the gauge now ----
        Lbl {
            x: 16
            y: 112
            text: qsTr("Sul gauge adesso")
        }
        Text {
            x: 16
            y: 128
            width: 336
            height: 30
            text: !tab.fresh ? "-" : tab.sensor.hasValue ? tab.fmtX10(
                                                               tab.sensor.valueX10) : tab.sensor.noSignal ? "NO SIGNAL" : "- - -"
            color: tab.sensor.noSignal ? "#F87171" : "#FFFFFF"
            font.pixelSize: 22
            font.bold: true
            verticalAlignment: Text.AlignVCenter
        }
        Text {
            readonly property bool same: tab.boardKey !== ""
                                         && tab.boardKey === tab.screenKey()
            x: 16
            y: 158
            width: 336
            height: 16
            text: !tab.supported ? qsTr("Il firmware della scheda non ha l'ingresso CAN: aggiornalo.") : tab.boardKey === "" ? "" : same ? qsTr("\u2713 il gauge usa già queste impostazioni") : qsTr("impostazioni cambiate: premi \"Invia alla scheda\"")
            color: !tab.supported ? "#F5A524" : same ? "#22C55E" : "#F87171"
            font.pixelSize: 12
            font.bold: true
            elide: Text.ElideRight
        }

        Rectangle {
            x: 0
            y: 184
            width: 368
            height: 1
            color: "#1B3050"
        }

        // ---- scale of the ring (CAN source only: the sensor uses its table) ----
        Item {
            x: 0
            y: 190
            width: 368
            height: 62
            opacity: tab.canUsable ? 1.0 : 0.4
            enabled: tab.canUsable

            Lbl {
                x: 16
                y: 0
                text: qsTr("Anello vuoto a")
            }
            Field {
                id: rminField
                x: 16
                y: 18
                width: 160
                text: "0"
                suffix: tab.unit
                onEdited: tab.markEdited()
            }
            Lbl {
                x: 192
                y: 0
                text: qsTr("Anello pieno a")
            }
            Field {
                id: rmaxField
                x: 192
                y: 18
                width: 160
                text: "100"
                suffix: tab.unit
                onEdited: tab.markEdited()
            }
        }

        // ---- big number in the center ----
        Lbl {
            x: 16
            y: 260
            text: qsTr("Numero grande al centro")
        }
        Chip {
            x: 16
            y: 278
            width: 164
            label: qsTr("Percentuale")
            selected: tab.mainValue === 0
            usable: tab.usable
            onPicked: {
                tab.mainValue = 0
                tab.markEdited()
            }
        }
        Chip {
            x: 188
            y: 278
            width: 164
            label: qsTr("Valore")
            selected: tab.mainValue === 1
            usable: tab.usable
            onPicked: {
                tab.mainValue = 1
                tab.markEdited()
            }
        }

        // ---- peak memory ----
        Lbl {
            x: 16
            y: 316
            text: qsTr("Memoria di picco sul display")
        }
        Chip {
            x: 16
            y: 334
            width: 108
            label: qsTr("Spenta")
            selected: tab.peakMode === 0
            usable: tab.usable
            onPicked: {
                tab.peakMode = 0
                tab.markEdited()
            }
        }
        Chip {
            x: 130
            y: 334
            width: 108
            label: qsTr("Massimo")
            selected: tab.peakMode === 1
            usable: tab.usable
            onPicked: {
                tab.peakMode = 1
                tab.markEdited()
            }
        }
        Chip {
            x: 244
            y: 334
            width: 108
            label: qsTr("Minimo")
            selected: tab.peakMode === 2
            usable: tab.usable
            onPicked: {
                tab.peakMode = 2
                tab.markEdited()
            }
        }
        Text {
            x: 16
            y: 372
            width: 250
            height: 26
            text: (tab.peaks.min === undefined
                   || tab.peaks.max === undefined) ? qsTr("Picchi: nessun valore ancora") : qsTr(
                                                         "Min %1   Max %2").arg(
                                                         tab.fmtX10(
                                                             tab.peaks.min)).arg(
                                                         tab.fmtX10(
                                                             tab.peaks.max))
            color: "#C9D6EA"
            font.pixelSize: 12
            font.bold: true
            elide: Text.ElideRight
            verticalAlignment: Text.AlignVCenter
        }
        // Forgets the peaks on the board (they start again from the next value).
        Chip {
            x: 272
            y: 370
            width: 80
            label: qsTr("Azzera")
            usable: tab.usable
            onPicked: {
                tab.backend.writeParam(tab.node, 0x48, 0, 0)
                tab.peaks = ({})
            }
        }
    }

    /* ================= ID list (over everything) ================= */

    // A click outside the list closes it.
    MouseArea {
        anchors.fill: parent
        visible: tab.listOpen
        z: 9
        onClicked: tab.listOpen = false
    }
    Rectangle {
        visible: tab.listOpen
        z: 10
        x: 56
        y: 162
        width: 300
        height: Math.min(Math.max(tab.ids.length, 1), 7) * 30 + 10
        radius: 8
        color: "#12274A"
        border.color: "#2A4570"
        border.width: 1

        Text {
            visible: tab.ids.length === 0
            x: 12
            y: 5
            width: 276
            height: 30
            text: qsTr("Nessun messaggio sul bus")
            color: "#8FA3BF"
            font.pixelSize: 13
            verticalAlignment: Text.AlignVCenter
        }
        ListView {
            x: 5
            y: 5
            width: 290
            height: parent.height - 10
            clip: true
            model: tab.ids
            delegate: Rectangle {
                width: 290
                height: 30
                radius: 6
                color: rowMouse.containsMouse ? "#1B3050" : "transparent"
                Text {
                    x: 8
                    width: 180
                    height: 30
                    text: modelData.text + (modelData.ext ? "  ext" : "")
                    color: "#FFFFFF"
                    font.family: "Consolas"
                    font.pixelSize: 14
                    verticalAlignment: Text.AlignVCenter
                }
                Text {
                    x: 190
                    width: 92
                    height: 30
                    text: qsTr("%1 msg/s").arg(modelData.hz)
                    color: "#8FA3BF"
                    font.pixelSize: 12
                    horizontalAlignment: Text.AlignRight
                    verticalAlignment: Text.AlignVCenter
                }
                MouseArea {
                    id: rowMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        idField.text = modelData.id.toString(16).toUpperCase()
                        tab.ext = modelData.ext
                        tab.listOpen = false
                        tab.markEdited()
                    }
                }
            }
        }
    }
}
