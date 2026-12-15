import QtQuick
import QtQuick.Dialogs
import QtQuick.Layouts
import QtQuick.Controls as Controls
import Quickshell
import Quickshell.Io
import qs.Commons as Commons
import qs.Ui as Ui

Ui.BarWidget {
    id: root
    moduleName: "phpup.stack"
    implicitWidth: launcher.implicitWidth
    implicitHeight: launcher.implicitHeight

    property string scriptPath: setting("scriptPath", Quickshell.env("HOME") + "/phpup/phpup.sh")
    property bool menuOpen: false
    property var snapshot: null
    property bool appsOpen: false
    property var apps: null
    readonly property var components: snapshot?.components ?? ({})
    readonly property bool complete: snapshot?.install.state === "complete"
    readonly property bool anyRunning: components.apache?.running === true
        || components.php?.running === true || components.mariadb?.running === true
    readonly property bool allRunning: components.apache?.running === true
        && components.php?.running === true && components.mariadb?.running === true
    readonly property string websiteRoot: localPath(snapshot?.paths?.www)

    function close() {
        menuOpen = false
        appsOpen = false
    }

    function showApps() {
        appsOpen = true
        if (!appRequest.running) appRequest.running = true
    }

    onAppsOpenChanged: menuScroll.contentY = 0

    function localPath(value) {
        return typeof value === "string" && value.length <= 4096
            && value.startsWith("/") && !/[\x00-\x1f\x7f]/.test(value) ? value : ""
    }

    function serviceStatus(service) {
        if (service?.running === true) return strings.t("running")
        return strings.t(service?.installed === true ? "stopped" : "missing")
    }

    function terminal(args, keepOpen = false) {
        close()
        const launcher = ["xdg-terminal-exec", "--"]
        if (!keepOpen) {
            Quickshell.execDetached(launcher.concat(["bash", root.scriptPath], args))
            return
        }
        // Keep service output and sudo's password prompt in a visible terminal.
        Quickshell.execDetached(launcher.concat(["bash", "-c",
            'message=$1; shift; bash "$@"; result=$?; printf "\n%s" "$message"; read -r; exit "$result"',
            "phpup", strings.t("closeTerminal"), root.scriptPath], args))
    }

    function openTarget(target) {
        close()
        Quickshell.execDetached(["xdg-open", target])
    }

    onMenuOpenChanged: {
        if (menuOpen && !status.running) status.running = true
    }

    Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

    FolderDialog {
        id: rootPicker
        title: strings.t("changeRoot")
        onAccepted: {
            const url = selectedFolder.toString()
            if (!url.startsWith("file:///")) return
            const path = root.localPath(decodeURIComponent(url.slice(7)))
            if (path !== "") root.terminal(["website-root", "--path", path], true)
        }
    }


    Process {
        id: status
        command: ["timeout", "8s", "bash", root.scriptPath, "status", "--json", "--fast"]
        stdout: StdioCollector { id: payload; waitForEnd: true }
        onExited: function(code) {
            root.snapshot = null
            if (code !== 0 || payload.text.length > 65536) return
            try {
                const data = JSON.parse(payload.text)
                if (data.schema === 1 && data.phpup?.script === "sh"
                        && ["absent", "partial", "complete"].includes(data.install?.state))
                    root.snapshot = data
            } catch (_) {
                // Invalid status output is rendered as unavailable.
            }
        }
    }

    Process {
        id: appRequest
        command: ["timeout", "8s", "bash", root.scriptPath, "apps", "--json"]
        stdout: StdioCollector { id: appPayload; waitForEnd: true }
        onExited: function(code) {
            root.apps = null
            if (code !== 0 || appPayload.text.length > 65536) return
            try {
                const data = JSON.parse(appPayload.text)
                if (data.schema === 1 && Array.isArray(data.apps)) {
                    root.apps = data.apps.slice(0, 100).filter(app =>
                        typeof app?.name === "string" && app.name.length <= 255
                        && app.name !== "" && !app.name.startsWith(".")
                        && !/[\x00-\x1f\x7f/]/.test(app.name))
                }
            } catch (_) {
                // Invalid output is rendered as unavailable.
            }
        }
    }

    Timer {
        interval: 5000
        repeat: true
        running: root.menuOpen
        onTriggered: if (!status.running) status.running = true
    }

    Ui.WidgetButton {
        id: launcher
        anchors.fill: parent
        bar: root.bar
        fixedWidth: Commons.Style.bar.iconSlot
        hasVisualContent: true

        BrandIcon {
            anchors.centerIn: parent
            width: Commons.Style.space(16)
            height: width
        }
        tooltipText: strings.t("menu")
        onPressed: function(button) {
            if (button !== Qt.LeftButton) return
            if (root.menuOpen) root.close()
            else root.menuOpen = true
        }
    }

    Ui.PopupCard {
        id: popup
        bar: root.bar
        owner: root
        anchorItem: root
        open: root.menuOpen
        contentWidth: fittedContentWidth(Commons.Style.space(290))
        contentHeight: fittedContentHeight(content.implicitHeight)

        Flickable {
            id: menuScroll
            width: parent.width
            height: parent.height
            contentHeight: content.implicitHeight
            flickableDirection: Flickable.VerticalFlick
            boundsBehavior: Flickable.StopAtBounds
            clip: true
            Controls.ScrollBar.vertical: Controls.ScrollBar {}

            Column {
                id: content
                width: parent.width
                spacing: Commons.Style.space(3)

                RowLayout {
                    width: parent.width
                    spacing: Commons.Style.space(7)
                    BrandIcon { Layout.preferredWidth: Commons.Style.space(20); Layout.preferredHeight: Layout.preferredWidth }
                    StatusLabel {
                        Layout.fillWidth: true
                        text: "phpup"
                        font.bold: true
                        font.pixelSize: Commons.Style.font.subtitle
                    }
                }
                Column {
                    width: parent.width
                    spacing: content.spacing
                    visible: !root.appsOpen

                    StatusLabel {
                        text: root.snapshot ? strings.t(root.snapshot.install.state)
                            : strings.t(status.running ? "checking" : "unavailable")
                    }
                    ServiceRow {
                        visible: !!root.snapshot
                        name: strings.t("apache")
                        componentName: "apache"
                        service: root.components.apache
                    }
                    ServiceRow {
                        visible: !!root.snapshot
                        name: strings.t("php")
                        componentName: "php"
                        service: root.components.php
                    }
                    ServiceRow {
                        visible: !!root.snapshot
                        name: strings.t("database")
                        componentName: "mariadb"
                        service: root.components.mariadb
                    }
                    MenuAction {
                        visible: root.websiteRoot !== ""
                        enabled: root.complete
                        text: strings.t("root").arg(root.websiteRoot)
                        tooltipText: strings.t("changeRoot")
                        onClicked: {
                            rootPicker.currentFolder = "file://" + root.websiteRoot.split("/").map(encodeURIComponent).join("/")
                            root.close()
                            rootPicker.open()
                        }
                    }

                    Rectangle {
                        width: parent.width
                        height: Commons.Style.space(1)
                        color: Qt.alpha(Commons.Color.popups.text, 0.18)
                    }

                    MenuAction {
                        visible: root.complete && !root.allRunning
                        text: strings.t("start")
                        onClicked: root.terminal(["start"], true)
                    }
                    MenuAction {
                        visible: root.complete && root.anyRunning
                        text: strings.t("stop")
                        onClicked: root.terminal(["stop"], true)
                    }
                    MenuAction {
                        visible: root.complete && root.anyRunning
                        text: strings.t("restart")
                        onClicked: root.terminal(["restart"], true)
                    }
                    MenuAction {
                        visible: !!root.snapshot && root.snapshot.install.state !== "absent"
                        text: strings.t("apps")
                        onClicked: root.showApps()
                    }
                    MenuAction {
                        visible: root.components.apache?.running === true
                        text: strings.t("site")
                        onClicked: root.openTarget("http://localhost/")
                    }
                    MenuAction {
                        visible: root.components.apache?.running === true && root.components.phpmyadmin?.installed === true
                        text: strings.t("admin")
                        onClicked: root.openTarget("http://localhost/phpmyadmin/")
                    }
                    MenuAction {
                        visible: root.snapshot?.install.state !== "absent" && root.websiteRoot !== ""
                        text: strings.t("files")
                        onClicked: root.openTarget(root.websiteRoot)
                    }
                    MenuAction {
                        visible: root.components.mariadb?.running === true
                        text: strings.t("backup")
                        onClicked: root.terminal(["dashboard", "backup"])
                    }
                    MenuAction {
                        visible: !!root.snapshot && !root.complete
                        text: strings.t(root.snapshot?.install.state === "partial" ? "repair" : "install")
                        onClicked: root.terminal(["dashboard", "install"])
                    }
                    MenuAction {
                        visible: root.complete
                        text: strings.t("update")
                        onClicked: root.terminal(["dashboard", "update"])
                    }
                    MenuAction {
                        visible: root.complete
                        text: strings.t("phpVersion")
                        onClicked: root.terminal(["dashboard", "fu"])
                    }
                    MenuAction {
                        visible: root.complete
                        text: strings.t("delete")
                        onClicked: root.terminal(["dashboard", "delete"])
                    }
                    MenuAction { text: strings.t("dashboard"); onClicked: root.terminal([]) }
                    MenuAction { text: strings.t("close"); onClicked: root.close() }
                }

                Column {
                    width: parent.width
                    spacing: content.spacing
                    visible: root.appsOpen

                    MenuAction {
                        text: strings.t("appsBack")
                        onClicked: root.appsOpen = false
                    }
                    StatusLabel {
                        visible: appRequest.running || !root.apps || root.apps.length === 0
                        text: strings.t(appRequest.running ? "appsLoading" : root.apps ? "appsEmpty" : "appsUnavailable")
                    }
                    StatusLabel {
                        visible: root.components.apache?.running !== true && !!root.apps?.length
                        text: strings.t("appsApacheStopped")
                    }
                    Repeater {
                        model: appRequest.running ? [] : root.apps ?? []
                        delegate: MenuAction {
                            required property var modelData
                            text: modelData.name
                            enabled: root.components.apache?.running === true
                            onClicked: root.openTarget("http://localhost/" + encodeURIComponent(modelData.name)
                                + (modelData.public === true ? "/public/" : "/")
                                + (modelData.entry === "index.htm" ? "index.htm" : ""))
                        }
                    }
                }
            }
        }
    }

    component BrandIcon: Image {
        source: Qt.resolvedUrl("phpup.svg")
        sourceSize: Qt.size(64, 64)
        fillMode: Image.PreserveAspectFit
        smooth: true
    }

    component ServiceRow: MenuAction {
        id: row
        property string name
        property string componentName
        property var service
        readonly property color stateColor: service?.running === true ? Commons.Color.accent
            : service?.installed === true ? Commons.Color.warning : Commons.Color.muted
        implicitHeight: serviceContent.implicitHeight + 2 * verticalPadding
        enabled: service?.installed === true
        tooltipText: enabled ? strings.t(service?.running === true ? "stopService" : "startService").arg(name) : ""
        onClicked: root.terminal(["service", service?.running === true ? "stop" : "start", componentName], true)

        RowLayout {
            id: serviceContent
            anchors.fill: parent
            anchors.leftMargin: row.horizontalPadding
            anchors.rightMargin: row.horizontalPadding
            spacing: Commons.Style.space(5)

            StatusLabel { Layout.fillWidth: true; text: row.name }
            Rectangle {
                Layout.preferredWidth: Commons.Style.space(5)
                Layout.preferredHeight: Layout.preferredWidth
                radius: width / 2
                color: row.stateColor
            }
            StatusLabel {
                text: root.serviceStatus(row.service)
                color: row.stateColor
            }
        }
    }

    component StatusLabel: Text {
        width: parent.width
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
        color: Commons.Color.popups.text
        font.family: Commons.Style.font.family
        font.pixelSize: Commons.Style.font.body
    }

    component MenuAction: Ui.Button {
        width: parent.width
        foreground: Commons.Color.popups.text
        focusable: true
        leftAlign: true
        horizontalPadding: Commons.Style.space(5)
        verticalPadding: Commons.Style.space(3)
    }
}
