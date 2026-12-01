package com.baeldung.async.producer;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.stereotype.Service;

import com.baeldung.domain.Order;

import jakarta.annotation.PostConstruct;
import lombok.extern.slf4j.Slf4j;

@Slf4j
@Service
public class OrderProducer {

    @Autowired
    private KafkaTemplate<String, Order> kafkaTemplate;

    // Create the Kafka producer at startup instead of on the first send.
    // Creating it runs ProducerConfig's static initializer, which loads
    // classes by name through the current thread's context class loader. The
    // first send happens inside the reactive chain and can land on a JDK
    // InnocuousThread, whose context loader is the system class loader - and
    // that cannot see classes nested in the Spring Boot fat jar. The
    // initializer then fails with ExceptionInInitializerError, the send is
    // lost, and ProducerConfig stays unusable for the life of the JVM.
    // @PostConstruct runs on the main thread, before the Kafka listener
    // containers start, so no message can be handled first. The producer is
    // shared and cached by the factory; the close() at the end of execute()
    // does not close it.
    @PostConstruct
    void createProducerEagerly() {
        kafkaTemplate.execute(producer -> null);
        log.info("Kafka producer created at startup.");
    }

    public void sendMessage(Order order) {
        log.info("Order processed to dispatch: {}", order);
        this.kafkaTemplate.send("orders", order.getId().toHexString(), order)
            .whenComplete((result, ex) -> {
                if (ex != null) {
                    log.error("Failed to publish order {} to Kafka", order.getId(), ex);
                }
            });
    }

}
