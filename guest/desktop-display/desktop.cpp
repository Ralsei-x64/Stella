// SPDX-License-Identifier: GPL-2.0-or-later
#include <kwin/core/output.h>
#include <kwin/core/outputbackend.h>
#include <kwin/core/renderloop.h>
#include <kwin/main.h>
#include <kwin/plugin.h>
#include <QSocketNotifier>
#include <QTimer>
#include <xcb/xcb.h>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

namespace {

// This connection belongs to the outer Gamescope server. Plasma starts its own
// Xwayland too, and the process DISPLAY can point to that one after startup.
class DesktopDisplay : public KWin::Plugin
{
public:
    explicit DesktopDisplay(xcb_connection_t *connection, xcb_window_t root)
        : connection(connection), root(root)
    {
        focusAtom = atom("GAMESCOPE_FOCUSED_WINDOW");
        refreshAtom = atom("GAMESCOPE_DISPLAY_REFRESH_RATE_FEEDBACK");
        pidAtom = atom("_NET_WM_PID");
        const uint32_t mask = XCB_EVENT_MASK_PROPERTY_CHANGE | XCB_EVENT_MASK_STRUCTURE_NOTIFY;
        xcb_change_window_attributes(connection, root, XCB_CW_EVENT_MASK, &mask);
        xcb_flush(connection);

        auto *notifier = new QSocketNotifier(xcb_get_file_descriptor(connection), QSocketNotifier::Read, this);
        connect(notifier, &QSocketNotifier::activated, this, [this, notifier] {
            if (xcb_connection_has_error(this->connection)) {
                notifier->setEnabled(false);
                return;
            }
            drainEvents();
        });
        updateTimer.setSingleShot(true);
        connect(&updateTimer, &QTimer::timeout, this, [this] { sync(); drainEvents(); });
        updateTimer.start(0);
    }
    ~DesktopDisplay() override { xcb_disconnect(connection); }

private:
    xcb_atom_t atom(const char *name) const
    {
        auto *reply = xcb_intern_atom_reply(connection, xcb_intern_atom(connection, false, strlen(name), name), nullptr);
        xcb_atom_t value = reply ? reply->atom : XCB_ATOM_NONE;
        free(reply);
        return value;
    }
    uint32_t property(xcb_window_t window, xcb_atom_t name) const
    {
        auto *reply = xcb_get_property_reply(connection, xcb_get_property(connection, false, window, name,
                                              XCB_GET_PROPERTY_TYPE_ANY, 0, 1), nullptr);
        uint32_t value = 0;
        if (reply && reply->format == 32 && xcb_get_property_value_length(reply) == sizeof(value))
            memcpy(&value, xcb_get_property_value(reply), sizeof(value));
        free(reply);
        return value;
    }
    QSize size(xcb_window_t window) const
    {
        auto *reply = xcb_get_geometry_reply(connection, xcb_get_geometry(connection, window), nullptr);
        QSize result = reply ? QSize(reply->width, reply->height) : QSize();
        free(reply);
        return result;
    }
    void drainEvents()
    {
        while (auto *event = xcb_poll_for_event(connection)) {
            const auto type = event->response_type & 0x7f;
            if (type == XCB_CONFIGURE_NOTIFY) {
                updateTimer.start(0);
            } else if (type == XCB_PROPERTY_NOTIFY) {
                const auto changed = reinterpret_cast<xcb_property_notify_event_t *>(event)->atom;
                if (changed == focusAtom || changed == refreshAtom)
                    updateTimer.start(0);
            }
            free(event);
        }
    }
    void resize(xcb_window_t window, int width, int height) const
    {
        const uint32_t dimensions[] = {uint32_t(width), uint32_t(height)};
        xcb_configure_window(connection, window, XCB_CONFIG_WINDOW_WIDTH | XCB_CONFIG_WINDOW_HEIGHT, dimensions);
    }
    void sync()
    {
        const auto window = property(root, focusAtom);
        if (!window || property(window, pidAtom) != uint32_t(getpid()))
            return;
        const QSize target = size(root);
        const QSize current = size(window);
        if (target.isEmpty() || current.isEmpty())
            return;
        const auto hz = property(root, refreshAtom);
        for (auto *output : KWin::kwinApp()->outputBackend()->outputs()) {
            if (output->name() != QStringLiteral("X11-0"))
                continue;
            const bool rateChanged = hz >= 24 && hz <= 1000 && output->renderLoop()->refreshRate() != int(hz * 1000);
            if (rateChanged)
                output->renderLoop()->setRefreshRate(int(hz * 1000));
            if (rateChanged && current == target) {
                // KWin 6.2 publishes a new Wayland mode on ConfigureNotify
                // only if the size changes. Refresh-only changes need one too.
                resize(window, target.width() > 1 ? target.width() - 1 : 2, target.height());
            }
            if (rateChanged || current != target) {
                resize(window, target.width(), target.height());
                xcb_flush(connection);
            }
        }
    }

    xcb_connection_t *connection;
    xcb_window_t root;
    xcb_atom_t focusAtom, refreshAtom, pidAtom;
    QTimer updateTimer;
};
}

class DesktopDisplayFactory : public KWin::PluginFactory
{
    Q_OBJECT
    Q_PLUGIN_METADATA(IID PluginFactory_iid FILE "metadata.json")
    Q_INTERFACES(KWin::PluginFactory)
public:
    std::unique_ptr<KWin::Plugin> create() const override
    {
        const auto display = qgetenv("STELLA_DESKTOP_PARENT_DISPLAY");
        if (display.isEmpty())
            return {};
        int screen = 0;
        auto *connection = xcb_connect(display.constData(), &screen);
        if (xcb_connection_has_error(connection)) {
            xcb_disconnect(connection);
            return {};
        }
        auto roots = xcb_setup_roots_iterator(xcb_get_setup(connection));
        while (screen-- > 0 && roots.rem)
            xcb_screen_next(&roots);
        if (!roots.rem) {
            xcb_disconnect(connection);
            return {};
        }
        return std::make_unique<DesktopDisplay>(connection, roots.data->root);
    }
};

#include "desktop.moc"
