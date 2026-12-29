// A plain vsomeip application on the other end of this example (interop.py runs it).
//
//   peer consume <seconds>                 subscribe to Blobly's events, print each one delivered
//   peer provide <seconds> plain|both      offer the command events, send them every 200 ms once
//                                          subscribed, print each level sent
//
// "both" sends 0x8010 and 0x8011 back to back, which vsomeip packs into one datagram by its
// default settings. vsomeip's own configuration (VSOMEIP_CONFIGURATION) comes from interop.py.
#include <vsomeip/vsomeip.hpp>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

static constexpr vsomeip::service_t service = 0x0100;
static constexpr vsomeip::instance_t blobly_instance = 1;
static constexpr vsomeip::instance_t vsomeip_instance = 2;
static constexpr vsomeip::eventgroup_t eventgroup = 1;
static constexpr auto udp = vsomeip::reliability_type_e::RT_UNRELIABLE;

static void print_event(const std::shared_ptr<vsomeip::message> &m) {
    const auto p = m->get_payload();
    std::string hex;
    for (unsigned i = 0; i < p->get_length(); i++) {
        char b[3];
        std::snprintf(b, sizeof b, "%02x", p->get_data()[i]);
        hex += b;
    }
    std::printf("EVENT %04x %d %s\n", m->get_method(), (int)m->is_valid_crc(), hex.c_str());
    std::fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    const bool consume = !std::strcmp(argv[1], "consume");
    const auto run_for = std::chrono::seconds(std::atoi(argv[2]));
    const bool both = argc > 3 && !std::strcmp(argv[3], "both");
    auto app = vsomeip::runtime::get()->create_application(consume ? "consumer" : "provider");
    if (!app->init()) return 2;
    std::atomic<bool> subscribed{false};

    if (consume) {
        app->register_message_handler(service, blobly_instance, vsomeip::ANY_METHOD, print_event);
        app->register_state_handler([&](vsomeip::state_type_e s) {
            if (s != vsomeip::state_type_e::ST_REGISTERED) return;
            app->request_service(service, blobly_instance, 1);
            for (vsomeip::event_t e : {0x8001, 0x8002, 0x8003, 0x8004})
                app->request_event(service, blobly_instance, e, {eventgroup}, vsomeip::event_type_e::ET_EVENT, udp);
            app->subscribe(service, blobly_instance, eventgroup, 1);
        });
    } else {
        app->register_state_handler([&](vsomeip::state_type_e s) {
            if (s != vsomeip::state_type_e::ST_REGISTERED) return;
            for (vsomeip::event_t e : {0x8010, 0x8011})
                app->offer_event(service, vsomeip_instance, e, {eventgroup}, vsomeip::event_type_e::ET_EVENT,
                                 std::chrono::milliseconds::zero(), false, true, nullptr, udp);
            app->offer_service(service, vsomeip_instance, 1);
        });
        app->register_subscription_handler(
                service, vsomeip_instance, eventgroup,
                [&](vsomeip::client_t, const vsomeip_sec_client_t *, const std::string &, bool on) {
                    subscribed = on;
                    return true;
                });
    }

    std::thread worker([&] {
        const auto end = std::chrono::steady_clock::now() + run_for;
        vsomeip::byte_t level = 40;
        while (std::chrono::steady_clock::now() < end) {
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
            if (consume || !subscribed) continue;
            level++;
            auto payload = [](std::vector<vsomeip::byte_t> b) { return vsomeip::runtime::get()->create_payload(b); };
            app->notify(service, vsomeip_instance, 0x8010, payload({level}), true);
            // the counter and CRC bytes are vsomeip's E2E protector's to fill
            if (both) app->notify(service, vsomeip_instance, 0x8011, payload({level, 0, 0}), true);
            std::printf("SENT %u\n", level);
            std::fflush(stdout);
        }
        app->stop();
    });
    app->start();
    worker.join();
    return 0;
}
