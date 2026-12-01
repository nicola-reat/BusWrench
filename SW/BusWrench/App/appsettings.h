#pragma once

#include <QObject>
#include <QString>

/*
 * AppSettings keeps the user settings on disk (QSettings), so they are still
 * there after the program is closed. QML reads and writes them directly:
 *   settings.bitrate      CAN speed in kbit/s (125, 250, 500, 1000)
 *   settings.autoRescan   scan the bus again after a firmware update
 *   settings.language     language of the program: "en" (the texts as written
 *                         in the code) or "it" (Italian translation). The first
 *                         time it follows the language of Windows.
 */
class AppSettings : public QObject
{
    Q_OBJECT
    Q_PROPERTY(int bitrate READ bitrate WRITE setBitrate NOTIFY bitrateChanged)
    Q_PROPERTY(bool autoRescan READ autoRescan WRITE setAutoRescan NOTIFY autoRescanChanged)
    Q_PROPERTY(QString language READ language WRITE setLanguage NOTIFY languageChanged)

public:
    explicit AppSettings(QObject *parent = nullptr);

    int bitrate() const { return m_bitrate; }
    bool autoRescan() const { return m_autoRescan; }
    QString language() const { return m_language; }

    void setBitrate(int kbit);
    void setAutoRescan(bool on);
    void setLanguage(const QString &lang);     // "en" or "it", anything else is ignored

signals:
    void bitrateChanged();
    void autoRescanChanged();
    void languageChanged();

private:
    int m_bitrate = 500;
    bool m_autoRescan = true;
    QString m_language = QStringLiteral("en");
};
