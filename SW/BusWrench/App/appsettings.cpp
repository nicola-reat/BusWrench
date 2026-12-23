#include "appsettings.h"

#include <QSettings>
#include <QLocale>

AppSettings::AppSettings(QObject *parent)
    : QObject(parent)
{
    // Read the saved values (the second argument is the default if nothing is saved yet).
    QSettings s;
    m_bitrate = s.value("can/bitrate", 500).toInt();
    m_autoRescan = s.value("update/autoRescan", true).toBool();
    m_adapter = s.value("can/adapter", QStringLiteral("auto")).toString();

    // Language: the saved one, or the one of Windows the first time
    // (Italian if Windows is in Italian, English for everything else).
    const QString windowsLang = QLocale::system().language() == QLocale::Italian
                                ? QStringLiteral("it") : QStringLiteral("en");
    const QString lang = s.value("ui/language", windowsLang).toString();
    m_language = (lang == QStringLiteral("it")) ? lang : QStringLiteral("en");
}

void AppSettings::setBitrate(int kbit)
{
    // Only the speeds shown in the Settings page are accepted.
    if (kbit != 125 && kbit != 250 && kbit != 500 && kbit != 1000)
        return;
    if (kbit == m_bitrate)
        return;
    m_bitrate = kbit;
    QSettings().setValue("can/bitrate", m_bitrate);
    emit bitrateChanged();
}

void AppSettings::setAutoRescan(bool on)
{
    if (on == m_autoRescan)
        return;
    m_autoRescan = on;
    QSettings().setValue("update/autoRescan", m_autoRescan);
    emit autoRescanChanged();
}

void AppSettings::setLanguage(const QString &lang)
{
    // Only the languages offered in the Settings page are accepted.
    if (lang != QStringLiteral("en") && lang != QStringLiteral("it"))
        return;
    if (lang == m_language)
        return;
    m_language = lang;
    QSettings().setValue("ui/language", m_language);
    emit languageChanged();
}

void AppSettings::setAdapter(const QString &port)
{
    const QString p = port.isEmpty() ? QStringLiteral("auto") : port;
    if (p == m_adapter)
        return;
    m_adapter = p;
    QSettings().setValue("can/adapter", m_adapter);
    emit adapterChanged();
}
