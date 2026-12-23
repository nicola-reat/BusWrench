// Copyright (C) 2024 The Qt Company Ltd.
// SPDX-License-Identifier: LicenseRef-Qt-Commercial OR GPL-3.0-only

#include <QApplication>
#include <QQmlApplicationEngine>

#include "autogen/environment.h"
#include <QQmlContext>
#include "canbackend.h"
#include "updatemanager.h"
#include "appsettings.h"          // user settings
#include <QIcon>
#include <QTranslator>                      // Italian texts (i18n/buswrench_it.ts)
#include "nodeconfig.h"                     // list of the known nodes
#include "pdmconfig.h"                      // parameters of a CAN_PDM board
int main(int argc, char *argv[])
{
    set_qt_environment();
    QApplication app(argc, argv);
    // Icon of the window and of the taskbar
    app.setWindowIcon(QIcon(":/icons/icon-256.png"));
    // Names used by QSettings to decide where the settings are saved.
    QCoreApplication::setOrganizationName("BusWrench");
    QCoreApplication::setApplicationName("BusWrench");
#ifdef BUSWRENCH_VERSION_STR
    QCoreApplication::setApplicationVersion(QStringLiteral(BUSWRENCH_VERSION_STR));
#endif
    QQmlApplicationEngine engine;

    AppSettings settings; //created after the names above are set
    engine.rootContext()->setContextProperty("settings", &settings);
    // Version of BusWrench and of Qt, shown in the Settings page
    engine.rootContext()->setContextProperty("appVersion", QCoreApplication::applicationVersion());
    engine.rootContext()->setContextProperty("qtVersion", QString::fromLatin1(qVersion()));

    // Language. The texts in the code are in English; the Italian ones come from
    // i18n/buswrench_it.ts, built into the program by CMake as buswrench_it.qm.
    // The translator is installed before the other objects are created, so
    // their first texts are already in the right language.
    QTranslator italian;
    auto applyLanguage = [&]() {
        QCoreApplication::removeTranslator(&italian);
        if (settings.language() == QStringLiteral("it")
            && italian.load(QStringLiteral(":/i18n/buswrench_it.qm")))
            QCoreApplication::installTranslator(&italian);
    };
    applyLanguage();
    NodeConfig nodes;                       // known nodes (ID, name, icon), saved on disk
    engine.rootContext()->setContextProperty("nodes", &nodes);   // visible in QML as "nodes"
    CanBackend can;
    can.devices()->setNodeConfig(&nodes);   // the device cards read name and icon from here
    engine.rootContext()->setContextProperty("can", &can);
    UpdateManager updater(&can);
    engine.rootContext()->setContextProperty("updater", &updater);
    PdmConfig pdm(&can);                    // configuration page of a CAN_PDM board
    engine.rootContext()->setContextProperty("pdm", &pdm);

    // A new language chosen in the Settings page is used at once: every qsTr()
    // of the pages is evaluated again, and the texts of the C++ objects are
    // read again by QML.
    QObject::connect(&settings, &AppSettings::languageChanged, &app, [&]() {
        applyLanguage();
        engine.retranslate();
        can.retranslate();
        updater.retranslate();
    });
    can.setBitrate(settings.bitrate());      // speed saved in the settings
    can.setAdapterPortAtStart(settings.adapter());   // adapter chosen in the Settings page
    QObject::connect(&can, &CanBackend::adapterPortChanged, &settings, [&]() {
        settings.setAdapter(can.adapterPort());
    });
    can.connectBus(); //Activate bus
    const QUrl url(mainQmlFile);
    QObject::connect(
        &engine, &QQmlApplicationEngine::objectCreated, &app,
        [url](QObject *obj, const QUrl &objUrl) {
            if (!obj && url == objUrl)
                QCoreApplication::exit(-1);
        }, Qt::QueuedConnection);

    engine.addImportPath(QCoreApplication::applicationDirPath() + "/qml");
    engine.addImportPath(":/");
    engine.load(url);

    if (engine.rootObjects().isEmpty())
        return -1;

    return app.exec();
}
