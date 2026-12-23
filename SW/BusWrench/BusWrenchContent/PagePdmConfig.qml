import QtQuick
import QtQuick.Controls

/*
 * PagePdmConfig.qml - configuration page of a CAN_PDM board (1000 x 700)
 * ======================================================================
 *
 * Shown instead of PageConfig (CAN_GAUGE) when the selected board is an STM32.
 *
 * Layout:  header + buttons | live tiles | tabs | content of the selected tab
 *   Outputs     one row per output: name, state and current, limits, priority, key, used
 *   Protection  temperature and battery thresholds, ALERT LED, fault times
 *   CAN         node, telemetry ID and period, keypad address, settings memory
 *   Keypad      the 15 keys with the outputs of this PDM, LED colour, brightness
 *   Inputs      not available yet
 *
 * Data: the C++ object "pdm" (PdmConfig) keeps the values of the board and the
 * changes made here. Every field shows pdm.value(param, index): the change if
 * there is one (orange border), otherwise the value of the board. A value the
 * board refused has a red border. Parameter numbers: pdm_param_ids.h.
 *
 * Given by App.qml: node, boardName, online, active, decSep.
 * The page opens the board itself (pdm.open) when it becomes active.
 */
Rectangle {
    id: page
    width: 1000
    height: 700
    color: "#071226"

    // ---- given by App.qml ----
    property int node: -1
    property string boardName: ""
    property bool online: false
    property bool active: false             // page visible
    property string decSep: "."

    // ---- state of the page ----
    property int tab: 0                     // 0 Outputs, 1 Protection, 2 CAN, 3 Keypad
    property int selKey: 1                  // key selected in the Keypad tab
    property bool askFactory: false         // confirmation of "Factory values" open

    readonly property var outNames: ["H1", "H2", "H3", "M1", "M2", "L1", "L2", "L3", "L4"]

    // ---- parameter numbers (pdm_param_ids.h) ----
    readonly property int pNode: 0x04
    readonly property int pCanKbit: 0x0A        // common to every board, kbit/s
    readonly property int pKeypadAddr: 0x50
    readonly property int pBrightness: 0x51
    readonly property int pTlmBase: 0x52
    readonly property int pTlmPeriod: 0x53
    readonly property int pTempWarn: 0x58
    readonly property int pAlertLed: 0x5F
    readonly property int pAlertHyst: 0x60
    readonly property int pBattWarn: 0x61
    readonly property int pShort: 0x68
    readonly property int pOlConfirm: 0x69
    readonly property int pOlDelay: 0x6A
    readonly property int pBattGain: 0x6B
    readonly property int pName: 0x70
    readonly property int pUsed: 0x71
    readonly property int pPriority: 0x72
    readonly property int pMax: 0x74
    readonly property int pInrush: 0x75
    readonly property int pInrushTime: 0x76
    readonly property int pShortA: 0x77
    readonly property int pOpenLoad: 0x78
    readonly property int pKey: 0x7B
    readonly property int pKeyColor: 0x7D
    readonly property int pInfoSource: 0xF0
    readonly property int pInfoSeq: 0xF1
    readonly property int pInfoVersion: 0xF2
    readonly property int pInfoNode: 0xF3

    // Opens the board when the page is shown, closes it when the page is left.
    function refresh() {
        if (active && node > 0)
            pdm.open(node)
        else
            pdm.close()
    }
    onActiveChanged: refresh()
    onNodeChanged: refresh()

    /* ---------- helpers ---------- */

    // Text typed by the user -> number (comma or point). NaN if not a number.
    function parseNum(t, hex) {
        var s = String(t).trim()
        if (hex) {
            s = s.replace(/^0[xX]/, "")
            return /^[0-9a-fA-F]{1,8}$/.test(s) ? parseInt(s, 16) : NaN
        }
        s = s.replace(",", ".")
        return /^[-+]?(\d+\.?\d*|\.\d+)$/.test(s) ? parseFloat(s) : NaN
    }
    function hexText(v, digits) {
        var s = Number(v).toString(16).toUpperCase()
        while (s.length < digits) s = "0" + s
        return "0x" + s
    }
    function num(v, decimals) { return Number(v).toFixed(decimals).replace(".", decSep) }

    // Value of a parameter, re-read when pdm.revision changes.
    function val(param, index) { pdm.revision; return pdm.value(param, index) }

    readonly property var live: pdm.live
    readonly property bool liveOk: live.online === true

    // Live data of one output: {on, fault, current, faultType} (empty if not received)
    function outLive(i) {
        var o = live.outputs
        return (o && o[i]) ? o[i] : ({})
    }

    readonly property var stateTexts: [qsTr("Starting"), qsTr("None"), qsTr("Output fault"),
                                       qsTr("Temperature"), qsTr("Battery low"), qsTr("Sleep")]

    // Keypad LED colours (KeypadLedColor_t of the firmware)
    readonly property var ledColors: [
        { id: 2, name: qsTr("Green"),   rgb: "#22C55E" },
        { id: 3, name: qsTr("Blue"),    rgb: "#3B82F6" },
        { id: 1, name: qsTr("Red"),     rgb: "#F87171" },
        { id: 4, name: qsTr("Yellow"),  rgb: "#F5D90A" },
        { id: 8, name: qsTr("Amber"),   rgb: "#F59E0B" },
        { id: 5, name: qsTr("Cyan"),    rgb: "#22D3EE" },
        { id: 6, name: qsTr("Magenta"), rgb: "#E879F9" },
        { id: 7, name: qsTr("White"),   rgb: "#F1F5F9" }
    ]
    function ledRgb(id) {
        for (var i = 0; i < ledColors.length; ++i)
            if (ledColors[i].id === id) return ledColors[i].rgb
        return "#22C55E"
    }

    /* ---------- reusable pieces ---------- */

    // A number field bound to one parameter.
    //   scale     board units per shown unit (1000: mA shown in A)
    //   decimals  digits shown after the separator
    //   hex       shown and typed as 0x..
    //   zeroText  text shown for 0 (e.g. "–" for "no key")
    // Inline components do not see the ids of this file: the field uses only
    // the context properties "pdm" and "settings".
    component NumField: Rectangle {
        id: nf
        property int param: 0
        property int idx: 0
        property real scale: 1
        property int decimals: 0
        property bool hex: false
        property int hexDigits: 3
        property string zeroText: ""
        property bool readOnly: false

        readonly property string sep: settings.language === "it" ? "," : "."
        readonly property var v: { pdm.revision; return pdm.value(param, idx) }
        readonly property bool changed: { pdm.revision; return pdm.isChanged(param, idx) }
        readonly property bool refused: { pdm.revision; return pdm.isRefused(param, idx) }
        // Same rules as the board: the reason, or "" if the value is fine
        readonly property string problem: { pdm.revision; return pdm.problem(param, idx) }
        readonly property bool bad: refused || problem !== ""

        function show(x) {
            if (x === undefined) return "–"
            if (x === 0 && zeroText !== "") return zeroText
            if (hex) {
                var h = Number(x).toString(16).toUpperCase()
                while (h.length < hexDigits) h = "0" + h
                return "0x" + h
            }
            return (x / scale).toFixed(decimals).replace(".", sep)
        }
        function parse(t) {
            var s = String(t).trim()
            if (zeroText !== "" && (s === "" || s === zeroText)) return 0
            if (hex) {
                s = s.replace(/^0[xX]/, "")
                return /^[0-9a-fA-F]{1,8}$/.test(s) ? parseInt(s, 16) : NaN
            }
            s = s.replace(",", ".")
            return /^[-+]?(\d+\.?\d*|\.\d+)$/.test(s) ? parseFloat(s) * scale : NaN
        }

        width: 60
        height: 26
        radius: 5
        color: "#0a1830"
        border.width: 1
        border.color: bad ? "#f87171" : changed ? "#f5a524"
                    : inp.activeFocus ? "#1e7bff" : "#2a4570"

        // The reason under the mouse
        HoverHandler { id: nfHover }
        ToolTip.visible: nfHover.hovered && nf.problem !== ""
        ToolTip.text: nf.problem
        ToolTip.delay: 300

        TextInput {
            id: inp
            anchors.fill: parent
            anchors.leftMargin: 6
            anchors.rightMargin: 6
            verticalAlignment: Text.AlignVCenter
            horizontalAlignment: nf.hex ? Text.AlignLeft : Text.AlignRight
            color: nf.bad ? "#fca5a5" : nf.changed ? "#ffd38a" : "#e6edf7"
            font.family: "Consolas"
            font.pixelSize: 13
            selectByMouse: true
            readOnly: nf.readOnly
            clip: true
            text: nf.show(nf.v)
            onEditingFinished: {
                var n = nf.parse(text)
                if (!isNaN(n))
                    pdm.setValue(nf.param, nf.idx, Math.round(n))
                text = Qt.binding(function() { return nf.show(nf.v) })
            }
        }
    }

    // A button of the header
    component HeadButton: Rectangle {
        id: hb
        property string label: ""
        property color textColor: "#ffffff"
        property bool usable: true
        signal clicked()
        height: 36
        radius: 8
        opacity: usable ? 1.0 : 0.4
        Text {
            anchors.fill: parent
            text: hb.label
            color: hb.textColor
            font.pixelSize: 13
            font.bold: true
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
        MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: if (hb.usable) hb.clicked()
        }
    }

    // A box with a title
    component Box: Rectangle {
        property string title: ""
        property string subtitle: ""
        radius: 10
        color: "#0e1a30"
        border.color: "#1a2b47"
        Text { x: 16; y: 12; text: parent.title; color: "#ffffff"; font.pixelSize: 14; font.bold: true }
        Text { x: 16; y: 32; text: parent.subtitle; color: "#8fa3bf"; font.pixelSize: 11 }
    }

    component Label: Text {
        color: "#c9d6ea"
        font.pixelSize: 13
        verticalAlignment: Text.AlignVCenter
    }

    /* ================= HEADER ================= */

    Rectangle {
        x: 28; y: 14; width: 64; height: 64; radius: 32
        color: "#0e2a52"
        Image {
            x: 17; y: 17; width: 30; height: 30
            source: "images/ico_zap.svg"
            fillMode: Image.PreserveAspectFit
        }
    }
    Text {
        x: 112; y: 18
        text: page.boardName !== "" ? page.boardName : qsTr("PDM ") + page.hexText(page.node, 2)
        color: "#ffffff"
        font.pixelSize: 26
        font.bold: true
    }
    Text {
        x: 112; y: 54
        color: "#c9d6ea"
        font.pixelSize: 14
        text: {
            var s = qsTr("CAN_PDM · STM32 · node ") + page.hexText(page.node, 2)
            var src = page.val(page.pInfoSource, 0)
            var seq = page.val(page.pInfoSeq, 0)
            if (src === 0 || src === 1)
                s += qsTr(" · settings from FRAM (copy %1, saved %2 times)").arg(src === 0 ? "A" : "B").arg(seq)
            else if (src === 2)
                s += qsTr(" · factory values (FRAM empty)")
            else if (src === 3)
                s += qsTr(" · factory values (FRAM error)")
            return s
        }
    }
    Rectangle {
        x: 882; y: 24; width: 90; height: 32; radius: 16
        color: page.online ? "#11392f" : "#3a1518"
        Rectangle { x: 14; y: 12; width: 8; height: 8; radius: 4; color: page.online ? "#22c55e" : "#f87171" }
        Text {
            x: 30; height: 32
            text: page.online ? qsTr("Online") : qsTr("Offline")
            color: page.online ? "#22c55e" : "#f87171"
            font.pixelSize: 13
            font.bold: true
            verticalAlignment: Text.AlignVCenter
        }
    }
    Rectangle { x: 28; y: 88; width: 944; height: 2; color: "#1e7bff" }

    /* ================= BUTTONS ================= */

    readonly property bool canUse: page.online && !pdm.busy

    HeadButton {
        x: 28; y: 102; width: 170
        color: "#16305a"
        label: qsTr("Read from board")
        usable: page.online && !pdm.busy
        onClicked: pdm.readAll()
    }
    HeadButton {
        x: 206; y: 102; width: 180
        color: "#1e7bff"
        label: qsTr("Send to board")
        usable: page.canUse && pdm.changes > 0
        onClicked: pdm.sendChanges()
    }
    HeadButton {
        x: 394; y: 102; width: 140
        color: "#16305a"
        label: qsTr("Save on board")
        usable: page.canUse && pdm.loaded
        onClicked: pdm.save()
    }
    Text {
        x: 548; y: 102; width: 270; height: 36
        horizontalAlignment: Text.AlignRight
        verticalAlignment: Text.AlignVCenter
        font.pixelSize: 13
        color: pdm.busy ? "#8fa3bf" : pdm.changes > 0 ? "#f5a524" : "#8fa3bf"
        text: pdm.busy ? qsTr("Working... %1 %").arg(pdm.progress)
            : pdm.changes > 0 ? qsTr("%n change(s) not written to the board", "", pdm.changes)
            : pdm.loaded ? qsTr("No changes") : qsTr("Values not read yet")
    }
    HeadButton {
        x: 832; y: 102; width: 140
        color: "#3a1518"
        textColor: "#f87171"
        label: qsTr("Factory")
        usable: page.canUse
        onClicked: page.askFactory = true
    }
    // Progress bar while reading or writing
    Rectangle {
        x: 28; y: 141; width: 944; height: 3; radius: 1
        color: "#1a2b47"
        visible: pdm.busy
        Rectangle { width: parent.width * pdm.progress / 100; height: 3; radius: 1; color: "#1e7bff" }
    }

    /* ================= LIVE TILES ================= */

    Row {
        x: 28; y: 150
        spacing: 10
        Repeater {
            model: 4
            Rectangle {
                width: 228.5; height: 58; radius: 10
                color: "#0e1a30"
                border.color: "#1a2b47"
                Text {
                    x: 14; y: 8
                    color: "#8fa3bf"; font.pixelSize: 11
                    text: [qsTr("Battery"), qsTr("Total current"), qsTr("Board temperature"), qsTr("Load shedding")][index]
                }
                Text {
                    x: 14; y: 26
                    font.pixelSize: index === 3 ? 16 : 19
                    font.bold: true
                    color: {
                        if (!page.liveOk) return "#5b6e8c"
                        if (index !== 3) return "#e6edf7"
                        return page.live.state === 1 ? "#22c55e" : "#f5a524"
                    }
                    text: {
                        if (!page.liveOk) return "–"
                        switch (index) {
                        case 0: return page.num(page.live.battV, 2) + " V"
                        case 1: return page.num(page.live.totalA, 1) + " A"
                        case 2: return page.num(page.live.tempC, 1) + " °C"
                        default:
                            var s = page.live.state
                            return "● " + (s >= 0 && s < page.stateTexts.length ? page.stateTexts[s] : s)
                        }
                    }
                }
            }
        }
    }

    /* ================= TABS ================= */

    Rectangle { x: 28; y: 251; width: 944; height: 1; color: "#1a2b47" }
    Repeater {
        model: [qsTr("Outputs"), qsTr("Protection"), qsTr("CAN"), qsTr("Keypad"), qsTr("Inputs")]
        Item {
            x: 28 + index * 118; y: 218; width: 118; height: 34
            Text {
                anchors.fill: parent
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                font.pixelSize: 14
                text: modelData + (index === 4 ? qsTr(" (soon)") : "")
                color: index === 4 ? "#4a5d7a" : page.tab === index ? "#ffffff" : "#8fa3bf"
            }
            Rectangle {
                y: 32; width: 118; height: 2; color: "#1e7bff"
                visible: page.tab === index
            }
            MouseArea {
                anchors.fill: parent
                enabled: index < 4
                cursorShape: Qt.PointingHandCursor
                onClicked: page.tab = index
            }
        }
    }

    /* ================= CONTENT ================= */

    Rectangle {
        id: panel
        x: 28; y: 264; width: 944; height: 424
        radius: 12
        color: "#0b1628"
        border.color: "#16243c"

        // Before the values arrive: a message instead of empty fields
        Text {
            anchors.centerIn: parent
            visible: !pdm.loaded && !pdm.busy
            color: "#8fa3bf"
            font.pixelSize: 14
            text: page.online ? qsTr("Values not read: press \"Read from board\"")
                              : qsTr("The board is offline")
        }

        /* ---------------- OUTPUTS ---------------- */
        Item {
            anchors.fill: parent
            visible: page.tab === 0 && pdm.loaded

            // Column titles
            Repeater {
                model: [
                    { x: 12,  t: qsTr("Out") },        { x: 52,  t: qsTr("Name") },
                    { x: 186, t: qsTr("State · current") },
                    { x: 400, t: qsTr("Continuous A") }, { x: 490, t: qsTr("Inrush A · s") },
                    { x: 618, t: qsTr("Short A") },    { x: 688, t: qsTr("Open load A") },
                    { x: 770, t: qsTr("Priority") },   { x: 852, t: qsTr("Key") },
                    { x: 896, t: qsTr("Used") }
                ]
                Text { x: modelData.x; y: 12; text: modelData.t; color: "#8fa3bf"; font.pixelSize: 11 }
            }
            Rectangle { x: 12; y: 32; width: 920; height: 1; color: "#1a2b47" }

            Repeater {
                model: 9
                Item {
                    id: row
                    x: 12; y: 36 + index * 42; width: 920; height: 42
                    readonly property int out: index
                    readonly property bool used: page.val(page.pUsed, out) === 1
                    readonly property var lv: page.outLive(out)
                    readonly property real maxA: (page.val(page.pMax, out) || 1) / 1000

                    Rectangle { y: 41; width: 920; height: 1; color: "#12203a" }

                    // Output
                    Rectangle {
                        x: 0; y: 9; width: 32; height: 24; radius: 5
                        color: "#16305a"
                        Text {
                            anchors.centerIn: parent
                            text: page.outNames[row.out]
                            color: "#ffffff"; font.pixelSize: 12; font.bold: true
                        }
                    }

                    Item {
                        anchors.fill: parent
                        opacity: row.used ? 1.0 : 0.45

                        // Name
                        Rectangle {
                            x: 40; y: 8; width: 130; height: 26; radius: 5
                            color: "#0a1830"
                            readonly property bool changed: { pdm.revision; return pdm.isTextChanged(page.pName, row.out) }
                            border.color: changed ? "#f5a524" : nameIn.activeFocus ? "#1e7bff" : "#2a4570"
                            TextInput {
                                id: nameIn
                                anchors.fill: parent
                                anchors.leftMargin: 7
                                anchors.rightMargin: 7
                                verticalAlignment: Text.AlignVCenter
                                color: parent.changed ? "#ffd38a" : "#e6edf7"
                                font.pixelSize: 13
                                maximumLength: 11
                                selectByMouse: true
                                clip: true
                                text: { pdm.revision; return pdm.text(page.pName, row.out) }
                                onEditingFinished: {
                                    pdm.setText(page.pName, row.out, text)
                                    text = Qt.binding(function() { pdm.revision; return pdm.text(page.pName, row.out) })
                                }
                            }
                        }

                        // State: a click switches the output (as a key press, not saved)
                        Rectangle {
                            id: stateBtn
                            x: 172; y: 10; width: 40; height: 22; radius: 11
                            readonly property bool usable: row.used && page.liveOk && row.lv.on !== undefined
                            color: row.lv.fault ? "#3a1518" : row.lv.on ? "#0f3a24" : "#13223a"
                            border.width: stateMa.containsMouse && usable ? 1 : 0
                            border.color: "#1e7bff"
                            Text {
                                anchors.centerIn: parent
                                font.pixelSize: 10; font.bold: true
                                text: row.lv.fault ? qsTr("FAULT") : row.lv.on ? qsTr("ON") : qsTr("OFF")
                                color: row.lv.fault ? "#f87171" : row.lv.on ? "#22c55e" : "#5b6e8c"
                            }
                            MouseArea {
                                id: stateMa
                                anchors.fill: parent
                                hoverEnabled: true
                                enabled: stateBtn.usable
                                cursorShape: Qt.PointingHandCursor
                                // In fault: ON again (the fault is reset), otherwise toggle
                                onClicked: pdm.setOutput(row.out, row.lv.fault ? true : !row.lv.on)
                            }
                        }
                        Text {
                            x: 212; y: 0; width: 60; height: 42
                            horizontalAlignment: Text.AlignRight
                            verticalAlignment: Text.AlignVCenter
                            font.pixelSize: 13
                            color: "#e6edf7"
                            text: row.lv.current !== undefined ? page.num(row.lv.current, 1) + " A" : "–"
                        }
                        Rectangle {
                            x: 280; y: 18; width: 100; height: 6; radius: 3
                            color: "#1a2b47"
                            Rectangle {
                                height: 6; radius: 3
                                width: row.lv.current !== undefined
                                       ? Math.min(1, row.lv.current / row.maxA) * parent.width : 0
                                color: row.lv.fault ? "#f87171" : "#22c55e"
                            }
                        }

                        // Limits
                        NumField { x: 400; y: 8; width: 60; param: page.pMax; idx: row.out; scale: 1000; decimals: 1 }
                        NumField { x: 490; y: 8; width: 52; param: page.pInrush; idx: row.out; scale: 1000; decimals: 0 }
                        Text { x: 546; y: 0; height: 42; text: qsTr("for"); color: "#5b6e8c"; font.pixelSize: 11; verticalAlignment: Text.AlignVCenter }
                        NumField { x: 568; y: 8; width: 42; param: page.pInrushTime; idx: row.out; scale: 1000; decimals: 1 }
                        NumField { x: 618; y: 8; width: 56; param: page.pShortA; idx: row.out; scale: 1000; decimals: 0 }
                        NumField { x: 688; y: 8; width: 56; param: page.pOpenLoad; idx: row.out; scale: 1000; decimals: 1 }

                        // Priority: a click goes High -> Medium -> Low -> High
                        Rectangle {
                            id: pri
                            x: 770; y: 10; width: 66; height: 22; radius: 11
                            readonly property var p: page.val(page.pPriority, row.out)
                            readonly property bool changed: { pdm.revision; return pdm.isChanged(page.pPriority, row.out) }
                            color: p === 1 ? "#3a1518" : p === 2 ? "#3a2a0e" : "#0e2a52"
                            border.width: changed ? 1 : 0
                            border.color: "#f5a524"
                            Text {
                                anchors.centerIn: parent
                                font.pixelSize: 11
                                text: pri.p === 1 ? qsTr("High") : pri.p === 2 ? qsTr("Medium") : pri.p === 3 ? qsTr("Low") : "–"
                                color: pri.p === 1 ? "#f87171" : pri.p === 2 ? "#f5a524" : "#7fb2ff"
                            }
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: pdm.setValue(page.pPriority, row.out, pri.p >= 3 || pri.p === undefined ? 1 : pri.p + 1)
                            }
                        }

                        // Key
                        NumField { x: 852; y: 8; width: 32; param: page.pKey; idx: row.out; zeroText: "–" }
                    }

                    // Used (always full opacity)
                    Rectangle {
                        id: usedSw
                        x: 896; y: 12; width: 34; height: 18; radius: 9
                        readonly property bool changed: { pdm.revision; return pdm.isChanged(page.pUsed, row.out) }
                        color: row.used ? "#1e7bff" : "#2a4570"
                        border.width: changed ? 1 : 0
                        border.color: "#f5a524"
                        Rectangle {
                            x: row.used ? 18 : 2; y: 2; width: 14; height: 14; radius: 7
                            color: row.used ? "#ffffff" : "#8fa3bf"
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: pdm.setValue(page.pUsed, row.out, row.used ? 0 : 1)
                        }
                    }
                }
            }
        }

        /* ---------------- PROTECTION ---------------- */
        Item {
            anchors.fill: parent
            visible: page.tab === 1 && pdm.loaded

            // One box per quantity: temperature (0.1 degC) and battery (mV)
            Repeater {
                model: 2
                Box {
                    id: pbox
                    readonly property bool isTemp: index === 0
                    readonly property int first: isTemp ? page.pTempWarn : page.pBattWarn
                    readonly property real scale: isTemp ? 10 : 1000
                    readonly property int dec: isTemp ? 1 : 2
                    x: 12 + index * 466; y: 12; width: 452; height: 304
                    title: isTemp ? qsTr("Board temperature") : qsTr("Battery voltage")
                    subtitle: isTemp ? qsTr("Outputs switched off by priority when the board gets hot")
                                     : qsTr("Outputs switched off by priority when the battery is low")

                    Text { x: 16; y: 58; text: qsTr("Level"); color: "#8fa3bf"; font.pixelSize: 11 }
                    Text { x: 216; y: 58; color: "#8fa3bf"; font.pixelSize: 11
                           text: pbox.isTemp ? qsTr("Off above °C") : qsTr("Off below V") }
                    Text { x: 326; y: 58; color: "#8fa3bf"; font.pixelSize: 11
                           text: pbox.isTemp ? qsTr("On below °C") : qsTr("On above V") }

                    // Warning, Low, Medium, Critical: params first, first+1/+2, +3/+4, +5/+6
                    Repeater {
                        model: 4
                        Item {
                            x: 16; y: 78 + index * 34; width: 420; height: 28
                            Rectangle {
                                y: 10; width: 8; height: 8; radius: 4
                                color: ["#f5a524", "#7fb2ff", "#f5a524", "#f87171"][index]
                            }
                            Label {
                                x: 16; height: 28
                                text: [qsTr("Warning"), qsTr("Low priority"), qsTr("Medium priority"), qsTr("All outputs")][index]
                            }
                            NumField {
                                x: 200; y: 1; width: 80
                                param: index === 0 ? pbox.first : pbox.first + index * 2 - 1
                                scale: pbox.scale; decimals: pbox.dec
                            }
                            NumField {
                                x: 310; y: 1; width: 80
                                visible: index > 0
                                param: pbox.first + index * 2
                                scale: pbox.scale; decimals: pbox.dec
                            }
                            Text { x: 316; height: 28; visible: index === 0; text: "—"; color: "#8fa3bf"; verticalAlignment: Text.AlignVCenter }
                        }
                    }

                    // Last line: ALERT LED (temperature) or calibration (battery)
                    Item {
                        x: 16; y: 214; width: 420; height: 28
                        Rectangle {
                            y: 10; width: 8; height: 8; radius: 4
                            color: pbox.isTemp ? "#f87171" : "#8fa3bf"
                        }
                        Label { x: 16; height: 28; text: pbox.isTemp ? qsTr("ALERT LED") : qsTr("Calibration") }
                        NumField {
                            x: 200; y: 1; width: 80
                            param: pbox.isTemp ? page.pAlertLed : page.pBattGain
                            scale: pbox.isTemp ? 10 : 1000
                            decimals: pbox.isTemp ? 1 : 3
                        }
                        // Hysteresis of the ALERT LED: the 4 values of the MCP9808
                        Row {
                            x: 310; y: 2
                            spacing: 4
                            visible: pbox.isTemp
                            Repeater {
                                model: ["0", "1.5", "3", "6"]
                                Rectangle {
                                    readonly property bool sel: page.val(page.pAlertHyst, 0) === index
                                    width: 30; height: 24; radius: 5
                                    color: sel ? "#0e2a52" : "#0a1830"
                                    border.color: sel ? (pdm.isChanged(page.pAlertHyst, 0) ? "#f5a524" : "#1e7bff") : "#2a4570"
                                    Text {
                                        anchors.centerIn: parent
                                        text: modelData.replace(".", page.decSep)
                                        color: "#e6edf7"; font.pixelSize: 11
                                    }
                                    MouseArea {
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: pdm.setValue(page.pAlertHyst, 0, index)
                                    }
                                }
                            }
                        }
                        Text { x: 316; height: 28; visible: !pbox.isTemp; text: qsTr("× measured")
                               color: "#8fa3bf"; font.pixelSize: 11; verticalAlignment: Text.AlignVCenter }
                    }
                    Text {
                        x: 312; y: 242; visible: pbox.isTemp
                        text: qsTr("hysteresis °C"); color: "#5b6e8c"; font.pixelSize: 10
                    }

                    // Live value
                    Rectangle {
                        x: 16; y: 264; width: 420; height: 28; radius: 6
                        color: "#0a1830"
                        Text {
                            x: 12; height: 28
                            verticalAlignment: Text.AlignVCenter
                            font.pixelSize: 12
                            color: "#c9d6ea"
                            text: !page.liveOk ? qsTr("No live value")
                                 : pbox.isTemp ? qsTr("Now %1 °C").arg(page.num(page.live.tempC, 1))
                                               : qsTr("Now %1 V").arg(page.num(page.live.battV, 2))
                        }
                    }
                }
            }

            // Fault detection times
            Box {
                x: 12; y: 326; width: 918; height: 86
                title: qsTr("Fault detection")
                Row {
                    x: 16; y: 44
                    spacing: 8
                    Label { height: 26; text: qsTr("Short circuit confirmed after") }
                    NumField { width: 56; param: page.pShort }
                    Label { height: 26; text: qsTr("ms") }
                    Item { width: 24; height: 1 }
                    Label { height: 26; text: qsTr("Open load confirmed after") }
                    NumField { width: 56; param: page.pOlConfirm }
                    Label { height: 26; text: qsTr("ms") }
                    Item { width: 24; height: 1 }
                    Label { height: 26; text: qsTr("Open load checked") }
                    NumField { width: 56; param: page.pOlDelay }
                    Label { height: 26; text: qsTr("ms after switch-on") }
                }
            }
        }

        /* ---------------- CAN ---------------- */
        Item {
            anchors.fill: parent
            visible: page.tab === 2 && pdm.loaded

            Box {
                x: 12; y: 12; width: 452; height: 400
                title: qsTr("Identity on the bus")
                subtitle: qsTr("The same firmware runs on PDM_1 and PDM_2: these values tell them apart")

                // Node: written and saved at once by its own button, used after a restart
                Label { x: 16; y: 62; height: 28; text: qsTr("Node (BusWrench)") }
                Rectangle {
                    x: 186; y: 63; width: 90; height: 26; radius: 5
                    color: "#0a1830"
                    border.color: nodeIn.activeFocus ? "#1e7bff" : "#2a4570"
                    TextInput {
                        id: nodeIn
                        anchors.fill: parent
                        anchors.leftMargin: 6
                        verticalAlignment: Text.AlignVCenter
                        color: "#e6edf7"
                        font.family: "Consolas"; font.pixelSize: 13
                        selectByMouse: true
                        text: { var v = page.val(page.pNode, 0); return v === undefined ? "" : page.hexText(v, 2) }
                    }
                }
                HeadButton {
                    x: 286; y: 61; width: 150; height: 30
                    color: "#16305a"
                    label: qsTr("Apply node")
                    usable: page.canUse
                    onClicked: {
                        var n = page.parseNum(nodeIn.text, true)
                        if (!isNaN(n)) pdm.setNode(n)
                    }
                }

                Label { x: 16; y: 102; height: 28; text: qsTr("Telemetry first ID") }
                NumField { x: 186; y: 103; width: 90; param: page.pTlmBase; hex: true; hexDigits: 3 }
                Text {
                    x: 286; y: 102; height: 28
                    verticalAlignment: Text.AlignVCenter
                    color: "#8fa3bf"; font.pixelSize: 12
                    text: { var b = page.val(page.pTlmBase, 0); return b === undefined ? ""
                            : qsTr("frames %1 … %2").arg(page.hexText(b, 3)).arg(page.hexText(b + 0x13, 3)) }
                }

                Label { x: 16; y: 142; height: 28; text: qsTr("Telemetry period") }
                NumField { x: 186; y: 143; width: 90; param: page.pTlmPeriod }
                Text { x: 286; y: 142; height: 28; text: qsTr("ms"); color: "#8fa3bf"; font.pixelSize: 12; verticalAlignment: Text.AlignVCenter }

                Label { x: 16; y: 182; height: 28; text: qsTr("Keypad address") }
                NumField { x: 186; y: 183; width: 90; param: page.pKeypadAddr; hex: true; hexDigits: 2 }
                Text { x: 286; y: 182; height: 28; text: "J1939"; color: "#8fa3bf"; font.pixelSize: 12; verticalAlignment: Text.AlignVCenter }

                // Bus speed: sent with "Send to board", saved at once, used after a restart
                Label { x: 16; y: 222; height: 28; text: qsTr("CAN speed (kbit/s)") }
                Row {
                    x: 186; y: 223; spacing: 6
                    readonly property var cur: page.val(page.pCanKbit, 0)
                    readonly property bool changed: { pdm.revision; return pdm.isChanged(page.pCanKbit, 0) }
                    id: kbitRow
                    Repeater {
                        model: [125, 250, 500, 1000]
                        Rectangle {
                            width: 56; height: 26; radius: 5
                            readonly property bool sel: kbitRow.cur === modelData
                            color: sel ? "#1e7bff" : "#0a1830"
                            border.color: sel && kbitRow.changed ? "#f5a524" : "#2a4570"
                            border.width: 1
                            opacity: kbitRow.cur === undefined ? 0.4 : 1.0
                            Text {
                                anchors.centerIn: parent
                                text: modelData
                                color: parent.sel ? "#ffffff" : "#c9d6ea"
                                font.pixelSize: 12
                            }
                            MouseArea {
                                anchors.fill: parent
                                enabled: kbitRow.cur !== undefined
                                cursorShape: Qt.PointingHandCursor
                                onClicked: pdm.setValue(page.pCanKbit, 0, modelData)
                            }
                        }
                    }
                }

                Rectangle {
                    x: 16; y: 266; width: 420; height: 118; radius: 8
                    color: "#2a1f0a"
                    border.color: "#5a4214"
                    Text {
                        anchors.fill: parent
                        anchors.margins: 10
                        wrapMode: Text.WordWrap
                        color: "#f5c76b"; font.pixelSize: 12
                        text: qsTr("Node change: saved at once, used after a restart. BusWrench restarts the board and scans the bus again. Put a new board alone on the bus the first time.")
                              + "\n" + qsTr("CAN speed: used after a restart. Set the same speed on the keypad, on every other board of the bus and on the USB-CAN adapter, or the PDM is no longer reachable. Without a valid firmware the bootloader listens at 250 kbit/s.")
                    }
                }
            }

            Box {
                x: 478; y: 12; width: 452; height: 400
                title: qsTr("Frames sent by this PDM")

                Repeater {
                    model: [
                        { t: qsTr("Status · battery · temperature"), o: [0x00] },
                        { t: qsTr("High outputs H1–H3 · faults"),   o: [0x10, 0x01] },
                        { t: qsTr("Medium outputs M1–M2 · faults"), o: [0x11, 0x02] },
                        { t: qsTr("Low outputs L1–L2 · faults"),    o: [0x12, 0x03] },
                        { t: qsTr("Low outputs L3–L4 · faults"),    o: [0x13, 0x04] }
                    ]
                    Item {
                        x: 16; y: 44 + index * 26; width: 420; height: 26
                        Text { height: 26; text: modelData.t; color: "#c9d6ea"; font.pixelSize: 12; verticalAlignment: Text.AlignVCenter }
                        Text {
                            width: 420; height: 26
                            horizontalAlignment: Text.AlignRight
                            verticalAlignment: Text.AlignVCenter
                            color: "#8fa3bf"; font.family: "Consolas"; font.pixelSize: 12
                            text: {
                                var b = page.val(page.pTlmBase, 0)
                                if (b === undefined) return "–"
                                var s = []
                                for (var i = 0; i < modelData.o.length; ++i)
                                    s.push(page.hexText(b + modelData.o[i], 3))
                                return s.join(" · ")
                            }
                        }
                        Rectangle { y: 25; width: 420; height: 1; color: "#16243c" }
                    }
                }

                Text { x: 16; y: 192; text: qsTr("Settings memory"); color: "#ffffff"; font.pixelSize: 14; font.bold: true }
                Repeater {
                    model: [qsTr("Source"), qsTr("Saved"), qsTr("Layout version"), qsTr("Node in use now")]
                    Item {
                        x: 16; y: 220 + index * 24; width: 420; height: 24
                        Text { text: modelData; color: "#8fa3bf"; font.pixelSize: 12 }
                        Text {
                            x: 150
                            font.pixelSize: 12
                            color: index === 0 && page.val(page.pInfoSource, 0) <= 1 ? "#22c55e"
                                 : index === 0 ? "#f5a524" : "#e6edf7"
                            text: {
                                var v
                                switch (index) {
                                case 0:
                                    v = page.val(page.pInfoSource, 0)
                                    return v === 0 ? qsTr("FRAM · copy A") : v === 1 ? qsTr("FRAM · copy B")
                                         : v === 2 ? qsTr("Factory values (FRAM empty)")
                                         : v === 3 ? qsTr("Factory values (FRAM error)") : "–"
                                case 1:
                                    v = page.val(page.pInfoSeq, 0)
                                    return v === undefined ? "–" : qsTr("%1 times").arg(v)
                                case 2:
                                    v = page.val(page.pInfoVersion, 0)
                                    return v === undefined ? "–" : String(v)
                                default:
                                    v = page.val(page.pInfoNode, 0)
                                    return v === undefined ? "–" : page.hexText(v, 2)
                                }
                            }
                        }
                    }
                }
            }
        }

        /* ---------------- KEYPAD ---------------- */
        Item {
            id: keypadTab
            anchors.fill: parent
            visible: page.tab === 3 && pdm.loaded

            // Outputs on key k (several outputs can share a key)
            function outputsOn(k) {
                var r = []
                for (var i = 0; i < 9; ++i)
                    if (page.val(page.pKey, i) === k)
                        r.push(i)
                return r
            }

            Rectangle {
                x: 12; y: 12; width: 560; height: 400; radius: 10
                color: "#0e1a30"
                border.color: "#1a2b47"

                Repeater {
                    model: 15
                    Rectangle {
                        id: keyTile
                        readonly property int k: index + 1
                        readonly property var outs: { pdm.revision; return keypadTab.outputsOn(k) }
                        readonly property bool anyOn: {
                            for (var i = 0; i < outs.length; ++i)
                                if (page.outLive(outs[i]).on) return true
                            return false
                        }
                        x: 14 + (index % 5) * 106; y: 14 + Math.floor(index / 5) * 126
                        width: 96; height: 118; radius: 12
                        color: "#060d1a"
                        border.width: page.selKey === k ? 2 : 1
                        border.color: page.selKey === k ? "#1e7bff" : "#1e2f4c"

                        Text { x: 10; y: 8; text: keyTile.k; color: "#8fa3bf"; font.pixelSize: 12 }
                        Rectangle {
                            x: 76; y: 10; width: 10; height: 10; radius: 5
                            visible: keyTile.outs.length > 0
                            color: keyTile.anyOn ? page.ledRgb(page.val(page.pKeyColor, keyTile.outs[0])) : "#1e2f4c"
                        }
                        Text {
                            anchors.centerIn: parent
                            visible: keyTile.outs.length === 0
                            text: qsTr("free"); color: "#4a5d7a"; font.pixelSize: 12
                        }
                        Column {
                            x: 8; width: 80
                            anchors.bottom: parent.bottom
                            anchors.bottomMargin: 10
                            spacing: 4
                            Repeater {
                                model: keyTile.outs
                                Rectangle {
                                    width: 80; height: lbl.implicitHeight + 8; radius: 5
                                    color: "#16305a"
                                    Text {
                                        id: lbl
                                        x: 6; y: 4; width: 68
                                        wrapMode: Text.WordWrap
                                        font.pixelSize: 11
                                        color: "#c9d6ea"
                                        text: { pdm.revision; return page.outNames[modelData] + " " + pdm.text(page.pName, modelData) }
                                    }
                                }
                            }
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: page.selKey = keyTile.k
                        }
                    }
                }
            }

            // Selected key
            Box {
                id: keyBox
                x: 586; y: 12; width: 346; height: 236
                title: qsTr("Key %1").arg(page.selKey)
                subtitle: qsTr("Outputs of this PDM switched by the key (click to add or remove)")
                readonly property var outs: { pdm.revision; return keypadTab.outputsOn(page.selKey) }

                Flow {
                    x: 16; y: 56; width: 314
                    spacing: 6
                    Repeater {
                        model: 9
                        Rectangle {
                            readonly property bool on: page.val(page.pKey, index) === page.selKey
                            readonly property bool usedOut: page.val(page.pUsed, index) === 1
                            width: 56; height: 26; radius: 6
                            color: on ? "#0e2a52" : "#0a1830"
                            border.color: on ? "#1e7bff" : "#2a4570"
                            opacity: usedOut ? 1.0 : 0.45
                            Text { anchors.centerIn: parent; text: page.outNames[index]; color: "#e6edf7"; font.pixelSize: 12; font.bold: parent.on }
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: pdm.setValue(page.pKey, index, parent.on ? 0 : page.selKey)
                            }
                        }
                    }
                }

                Label { x: 16; y: 136; height: 24; text: qsTr("Mode") }
                Text { x: 140; y: 136; height: 24; text: qsTr("Toggle (momentary: soon)"); color: "#8fa3bf"; font.pixelSize: 12; verticalAlignment: Text.AlignVCenter }

                Label { x: 16; y: 168; height: 24; text: qsTr("LED when on") }
                Row {
                    x: 140; y: 168
                    spacing: 6
                    Repeater {
                        model: page.ledColors
                        Rectangle {
                            readonly property bool sel: keyBox.outs.length > 0
                                                        && page.val(page.pKeyColor, keyBox.outs[0]) === modelData.id
                            width: 18; height: 18; radius: 9
                            color: modelData.rgb
                            opacity: keyBox.outs.length > 0 ? 1.0 : 0.3
                            border.width: sel ? 3 : 0
                            border.color: "#ffffff"
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                // Same colour for every output on the key
                                onClicked: {
                                    for (var i = 0; i < keyBox.outs.length; ++i)
                                        pdm.setValue(page.pKeyColor, keyBox.outs[i], modelData.id)
                                }
                            }
                        }
                    }
                }
                Label { x: 16; y: 200; height: 24; text: qsTr("LED when off") }
                Text { x: 140; y: 200; height: 24; text: qsTr("Off"); color: "#8fa3bf"; font.pixelSize: 12; verticalAlignment: Text.AlignVCenter }
            }

            // Keypad: brightness and fault colours
            Box {
                x: 586; y: 260; width: 346; height: 152
                title: qsTr("Keypad")

                Label { x: 16; y: 40; height: 24; text: qsTr("Brightness") }
                Rectangle {
                    id: bright
                    x: 120; y: 49; width: 150; height: 6; radius: 3
                    color: "#1a2b47"
                    readonly property var v: page.val(page.pBrightness, 0)
                    Rectangle { width: parent.width * (bright.v || 0) / 100; height: 6; radius: 3; color: "#1e7bff" }
                    Rectangle {
                        x: parent.width * (bright.v || 0) / 100 - 8; y: -5; width: 16; height: 16; radius: 8
                        color: "#ffffff"
                        border.width: pdm.isChanged(page.pBrightness, 0) ? 2 : 0
                        border.color: "#f5a524"
                    }
                    MouseArea {
                        anchors.fill: parent
                        anchors.margins: -8
                        cursorShape: Qt.PointingHandCursor
                        function setFrom(mx) {
                            var p = Math.round(Math.max(0, Math.min(1, (mx - 8) / bright.width)) * 100)
                            pdm.setValue(page.pBrightness, 0, p)
                        }
                        onPressed: (m) => setFrom(m.x)
                        onPositionChanged: (m) => { if (pressed) setFrom(m.x) }
                    }
                }
                Text { x: 284; y: 40; height: 24; text: (bright.v === undefined ? "–" : bright.v) + " %"; color: "#e6edf7"; font.pixelSize: 13; verticalAlignment: Text.AlignVCenter }

                Text { x: 16; y: 74; text: qsTr("LED on a fault (fixed)"); color: "#8fa3bf"; font.pixelSize: 11 }
                Repeater {
                    model: [
                        { c: "#F5D90A", t: qsTr("Open load"),     d: qsTr("yellow, blinking") },
                        { c: "#F59E0B", t: qsTr("Overcurrent"),   d: qsTr("amber, blinking") },
                        { c: "#F87171", t: qsTr("Short circuit"), d: qsTr("red, blinking") }
                    ]
                    Item {
                        x: 16; y: 92 + index * 18; width: 314; height: 18
                        Rectangle { y: 5; width: 8; height: 8; radius: 4; color: modelData.c }
                        Text { x: 14; text: modelData.t; color: "#c9d6ea"; font.pixelSize: 12 }
                        Text { width: 314; horizontalAlignment: Text.AlignRight; text: modelData.d; color: "#8fa3bf"; font.pixelSize: 12 }
                    }
                }
            }
        }
    }

    /* ================= FACTORY CONFIRMATION ================= */

    Rectangle {
        anchors.fill: parent
        visible: page.askFactory
        color: "#cc050b16"
        MouseArea { anchors.fill: parent }          // blocks the page behind

        Rectangle {
            anchors.centerIn: parent
            width: 460; height: 190; radius: 12
            color: "#0e1a30"
            border.color: "#3a1518"
            Text { x: 24; y: 20; text: qsTr("Factory values?"); color: "#ffffff"; font.pixelSize: 18; font.bold: true }
            Text {
                x: 24; y: 54; width: 412
                wrapMode: Text.WordWrap
                color: "#c9d6ea"; font.pixelSize: 13
                text: qsTr("Every setting of this PDM goes back to the factory value and is saved. Node, telemetry ID and keypad address are kept.")
            }
            HeadButton {
                x: 24; y: 130; width: 196
                color: "#16305a"
                label: qsTr("Cancel")
                onClicked: page.askFactory = false
            }
            HeadButton {
                x: 240; y: 130; width: 196
                color: "#3a1518"
                textColor: "#f87171"
                label: qsTr("Restore factory values")
                onClicked: { page.askFactory = false; pdm.factoryReset() }
            }
        }
    }
}
