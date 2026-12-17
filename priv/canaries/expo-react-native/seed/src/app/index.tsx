import { router } from 'expo-router';
import { SafeAreaView, ScrollView, StyleSheet, Text } from 'react-native';
import { RequestRow } from './RequestRow';

const SAMPLE = [{ id: '1', title: 'Rear brake rubbing', bike: 'Green commuter', status: 'open' }];

export default function Home() {
  return (
    <SafeAreaView style={styles.screen}>
      <Text style={styles.heading}>Fixit</Text>
      <ScrollView>
        {SAMPLE.map((item) => (
          <RequestRow key={item.id} item={item} onPress={() => router.push('/requests')} />
        ))}
      </ScrollView>
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#f6f3ee', padding: 16 },
  heading: { fontSize: 28, fontWeight: '700', color: '#0b6e4f', marginBottom: 16 },
});
